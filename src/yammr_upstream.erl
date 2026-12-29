% The upstream registry maintains the canonical list of all active nodes in the
% pool and monitors them
-module(yammr_upstream).
-export([start_link/0, stop/0, register/2, unregister/1, list/0]).
-export([init/1, handle_info/2, handle_call/3, handle_cast/2]).
-behaviour(gen_server).

-include_lib("khepri/include/khepri.hrl").
-include("yammr_defaults.hrl").
-define(UPSTREAMS, [<<"yammr">>, <<"upstreams">>]).

%%%%% Public API

start_link() ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

stop() ->
    gen_server:stop(?MODULE).

-spec register(string(), binary()) -> ok.
register(Url, Token) ->
    gen_server:call(?MODULE, {register, Url, Token}).

-spec unregister(pos_integer() | binary()) -> ok.
unregister(Id) ->
    gen_server:call(?MODULE, {unregister, Id}).

list() ->
    khepri:get_many(?UPSTREAMS ++ [?KHEPRI_WILDCARD_STAR]).

%% Required gen_server callbacks
%% State variable is simply the timer reference
init([]) ->
    % List all registered upstreams, and then create monitoring timers for each
    % with random offset to prevent thundering herds
    % TODO: Maybe replace with khepri:fold instead of building an intermediate
    %       map?
    {ok, Upstreams} = list(),
    F =
        fun(Node, _Data, Acc) ->
            {?UPSTREAMS, [Id]} = lists:split(length(?UPSTREAMS), Node),
            When =
                1000 * (?DEFAULT_MONITOR_INTERVAL + rand:uniform(?DEFAULT_MONITOR_INTERVAL_JITTER)),
            TRef = erlang:send_after(When, self(), {monitor, Id}),
            [TRef | Acc]
        end,
    TRefs = maps:fold(F, [], Upstreams),
    % Keep the timer references around so we can clean them nicely
    {ok, #{timer_refs => TRefs}}.

handle_call({register, Url, Token}, _From, #{timer_refs := TRefs} = State) ->
    % Register with Khepri, then create a monitoring loop
    Ret = {ok, Id} = khepri_register(Url, Token),
    % Send the first monitor right away
    TRef = erlang:send_after(0, self(), {monitor, Id}),
    {reply, Ret, State#{timer_refs => [TRef | TRefs]}};
handle_call({unregister, Id}, _From, State) ->
    khepri_unregister(Id),
    {reply, ok, State};
handle_call(_Msg, _From, State) ->
    {reply, ok, State}.

handle_cast(_Msg, State) ->
    {noreply, State}.

%% Callbacks and internal API
handle_info({monitor, Id}, State) ->
    % Maybe a very slight race here? But this module is the only one that
    % operates on the upstreams. Maybe need to be refactored to be atomic if
    % that invariant changes.
    case khepri:exists(?UPSTREAMS ++ [Id]) of
        true ->
            % call Gun here
            logger:notice("Monitoring ~p", [Id]),
            {ok, #{url := Url, token := Token}} = khepri:get(?UPSTREAMS ++ [Id]),
            % Async
            monitor_one(Id, Url, Token),
            % Start a new timer at the usual interval
            erlang:send_after(1000 * ?DEFAULT_MONITOR_INTERVAL, self(), {monitor, Id});
        false ->
            logger:notice("~p doesn't exist, dropping monitors", [Id]),
            ok
    end,
    {noreply, State};
handle_info({monitor_result, _From, Id, Status, Body}, State) ->
    case Status of
        200 ->
            logger:notice("Got result from ~p (~p bytes)", [Id, byte_size(Body)]),
            khepri_update(Id, active, erlang:system_time(seconds), Body);
        _ ->
            logger:notice("Got result but unexpected status code: ~p", [Status]),
            khepri_update(Id, inactive, erlang:system_time(seconds), <<>>)
    end,
    {noreply, State};
handle_info({monitor_error, _From, Id, Reason}, State) ->
    logger:notice("Failed to get result from ~p: ~p", [Id, Reason]),
    khepri_update(Id, inactive, erlang:system_time(seconds), <<>>),
    {noreply, State}.

next_id() ->
    CounterPath = [<<"_meta">>, <<"entry_seq">>],
    TxFun = fun() ->
        {ok, N} = khepri_tx:get_or(CounterPath, 0),
        Id = N + 1,
        ok = khepri_tx:put(CounterPath, Id),
        Id
    end,
    {ok, Id} = khepri:transaction(TxFun),
    integer_to_binary(Id).

khepri_unregister(Id) when is_integer(Id) ->
    khepri_unregister(integer_to_binary(Id));
khepri_unregister(Id) ->
    ok = khepri:delete(?UPSTREAMS ++ [Id]).

khepri_register(Url, Token) ->
    % Break Url down into parts
    Data = #{
        url => uri_string:parse(Url),
        token => Token,
        created => os:system_time(second)
    },
    Id = next_id(),
    ok = khepri:put(?UPSTREAMS ++ [Id], Data),
    {ok, Id}.

khepri_update(Id, Status, When, ResponseBody) ->
    TxFun =
        fun() ->
            {ok, Data} = khepri_tx:get(?UPSTREAMS ++ [Id]),
            case Status of
                active ->
                    khepri_tx:put(?UPSTREAMS ++ [Id], Data#{
                        last_checked => When, status => active, models => ResponseBody
                    });
                inactive ->
                    khepri_tx:put(?UPSTREAMS ++ [Id], Data#{
                        last_checked => When, status => inactive
                    })
            end
        end,
    {ok, ok} = khepri:transaction(TxFun),
    ok.

monitor_one(Id, Url, Token) ->
    #{host := Host, path := Path} = Url,
    Scheme = maps:get(scheme, Url, "http"),
    Port =
        case maps:is_key(port, Url) of
            true ->
                maps:get(port, Url);
            false ->
                case Scheme of
                    "http" -> 80;
                    "https" -> 443
                end
        end,
    ModelPath =
        case Path of
            P when P =:= [] orelse P =:= "/" -> "/v1/models";
            P -> P ++ "/v1/models"
        end,
    Transport =
        case Scheme of
            "http" -> tcp;
            "https" -> tls
        end,
    GunUrl = #{
        host => Host,
        port => Port,
        transport => Transport,
        path => ModelPath
    },
    yammr_monitor_sup:start_fetch(self(), Id, GunUrl, Token).
