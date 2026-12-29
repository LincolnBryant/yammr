%%%-------------------------------------------------------------------
%% @doc yammr top level supervisor.
%% @end
%%%-------------------------------------------------------------------

-module(yammr_sup).

-behaviour(supervisor).

-export([start_link/1]).

-export([init/1]).

-define(SERVER, ?MODULE).

start_link(ConfigPath) ->
    supervisor:start_link({local, ?SERVER}, ?MODULE, [ConfigPath]).

init([ConfigPath]) ->
    SupFlags = #{
        strategy => one_for_one,
        intensity => 3,
        period => 5
    },
    ChildSpecs = [
        #{
            id => yammr_config,
            start => {yammr_config, start_link, [ConfigPath]}
        },
        #{
            id => yammr_auth_store,
            start => {yammr_auth_store, start_link, []}
        },
        #{
            id => yammr_oauth_sup,
            start => {yammr_oauth_sup, start_link, []},
            type => supervisor
        },
        #{
            id => yammr_monitor_sup,
            start => {yammr_monitor_sup, start_link, []},
            type => supervisor
        }
    ],
    {ok, {SupFlags, ChildSpecs}}.

%% internal functions
