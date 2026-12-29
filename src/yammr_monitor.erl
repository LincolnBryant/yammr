-module(yammr_monitor).
-behaviour(gen_server).

%% API
-export([start_link/4]).

%% gen_server callbacks
-export([
    init/1,
    handle_call/3,
    handle_cast/2,
    handle_info/2,
    terminate/2,
    code_change/3
]).

start_link(Caller, Id, Url, Token) ->
    gen_server:start_link(?MODULE, [Caller, Id, Url, Token], []).

init([Caller, Id, Url, Token]) ->
    #{host := Host, port := Port, transport := Transport, path := Path} = Url,
    case gun:open(Host, Port, #{transport => Transport}) of
        {ok, ConnPid} ->
            Headers = [
                {<<"accept">>, <<"application/json">>},
                {<<"authorization">>, <<"Bearer ", Token/binary>>}
            ],
            StreamRef = gun:get(ConnPid, Path, Headers),
            {ok, #{
                caller => Caller,
                id => Id,
                conn_pid => ConnPid,
                stream_ref => StreamRef,
                status => undefined,
                body => <<>>
            }};
        {error, Reason} ->
            Caller ! {monitor_error, self(), Reason},
            {stop, normal}
    end.

handle_call(_Request, _From, State) ->
    {reply, ok, State}.

handle_cast(_Msg, State) ->
    {noreply, State}.

%% Headers arrived, no body
handle_info(
    {gun_response, ConnPid, StreamRef, fin, Status, _Headers},
    #{caller := Caller, id := Id, conn_pid := ConnPid, stream_ref := StreamRef} = State
) ->
    Caller ! {monitor_result, self(), Id, Status, <<>>},
    {stop, normal, State};
%% Headers arrived, body follows
handle_info(
    {gun_response, ConnPid, StreamRef, nofin, Status, _Headers},
    #{conn_pid := ConnPid, stream_ref := StreamRef} = State
) ->
    {noreply, State#{status := Status}};
%% Body chunk
handle_info(
    {gun_data, ConnPid, StreamRef, nofin, Data},
    #{conn_pid := ConnPid, stream_ref := StreamRef, body := Acc} = State
) ->
    {noreply, State#{body := <<Acc/binary, Data/binary>>}};
%% Final body chunk -> send to caller and stop
handle_info(
    {gun_data, ConnPid, StreamRef, fin, Data},
    #{
        caller := Caller,
        id := Id,
        conn_pid := ConnPid,
        stream_ref := StreamRef,
        status := Status,
        body := Acc
    } = State
) ->
    FullBody = <<Acc/binary, Data/binary>>,
    Caller ! {monitor_result, self(), Id, Status, FullBody},
    {stop, normal, State};
%% Errors / disconnects
handle_info(
    {gun_error, ConnPid, _StreamRef, Reason},
    #{caller := Caller, id := Id, conn_pid := ConnPid} = State
) ->
    Caller ! {monitor_error, self(), Id, Reason},
    {stop, normal, State};
handle_info(
    {gun_down, ConnPid, _Proto, Reason, _Killed},
    #{caller := Caller, id := Id, conn_pid := ConnPid} = State
) ->
    Caller ! {monitor_error, self(), Id, Reason},
    {stop, normal, State};
handle_info(_Info, State) ->
    {noreply, State}.

terminate(_Reason, #{conn_pid := ConnPid}) when is_pid(ConnPid) ->
    gun:close(ConnPid),
    ok;
terminate(_Reason, _State) ->
    ok.

code_change(_OldVsn, State, _Extra) ->
    {ok, State}.
