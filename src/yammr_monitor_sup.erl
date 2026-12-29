-module(yammr_monitor_sup).
-behaviour(supervisor).

%% API
-export([start_link/0, start_fetch/4]).

%% supervisor callback
-export([init/1]).

start_link() ->
    supervisor:start_link({local, ?MODULE}, ?MODULE, []).

%% Pass the Caller pid explicitly (self() in the calling process)
start_fetch(Caller, Id, Url, Token) ->
    supervisor:start_child(?MODULE, [Caller, Id, Url, Token]).

init([]) ->
    SupFlags = #{
        strategy => simple_one_for_one,
        intensity => 0,
        period => 1
    },
    ChildSpec = #{
        id => yammr_monitor,
        start => {yammr_monitor, start_link, []},
        restart => temporary,
        shutdown => 5000,
        type => worker,
        modules => [yammr_monitor]
    },
    {ok, {SupFlags, [ChildSpec]}}.
