% The upstream registry maintains the canonical list of all active nodes in the
% pool and monitors them
-module(yammr_upstream).
-export([start_link/0, stop/0, register/3, unregister/1, list/0]).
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

-spec register(string(), ssh | direct, binary()) -> ok.
register(Address, Mode, Token) ->
    gen_server:call(?MODULE, {register, Address, Mode, Token}).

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
    {ok, Upstreams} = list(),
    F = 
        fun(Node, #{ address := A, token := T }, Acc) ->
            {?UPSTREAMS, [Id]} = lists:split(length(?UPSTREAMS),Node),
            When = 1000 * (?DEFAULT_MONITOR_INTERVAL + rand:uniform(?DEFAULT_MONITOR_INTERVAL_JITTER)),
            TRef = erlang:send_after(When, self(), {monitor, {Id, A, T}}),
            [ TRef | Acc ]
        end,
    TRefs = maps:fold(F, [], Upstreams),
    % Keep the timer references around so we can clean them nicely
    {ok, #{ timer_refs => TRefs }}.

handle_call({register, A, M, T}, _From, #{ timer_refs := TRefs } = State) ->
    % Register with Khepri, then create a monitoring loop
    Ret = {ok, Id} = khepri_register(A, M, T),
    % Send the first monitor right away
    TRef = erlang:send_after(0, self(), {monitor, {Id, A, T}}),
    {reply, Ret, State#{ timer_refs => [ TRef | TRefs ]}};
handle_call({unregister, Id}, _From, State) ->
    khepri_unregister(Id),
    {reply, ok, State};
handle_call(_Msg, _From, State) ->
    {reply, ok, State}.

handle_cast(_Msg, State) ->
    {noreply, State}.

%% Callbacks and internal API
handle_info({monitor, Who}, State) ->
    {Id, _Address, _Token} = Who,
    case khepri:exists(?UPSTREAMS ++ [Id]) of
        true -> 
            % call Gun here
            logger:notice("Monitoring ~p", [Who]),
            % Start a new timer at the usual interval
            erlang:send_after(1000 * ?DEFAULT_MONITOR_INTERVAL, self(), {monitor, Who});
        false ->
            logger:debug("~p doesn't exist, dropping monitors", [Id]),
            ok
    end,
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

khepri_register(Address, Mode, Token) when Mode =:= ssh orelse Mode =:= direct ->
    Data = #{
        address => Address,
        token => Token,
        created => os:system_time(second),
        mode => Mode
    },
    Id = next_id(),
    ok = khepri:put(?UPSTREAMS ++ [Id], Data),
    {ok, Id}.
