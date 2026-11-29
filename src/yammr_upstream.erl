% The upstream registry maintains the canonical list of all active nodes in the
% pool
-module(yammr_upstream).
-export([register/2, unregister/1, list/0]).

-include_lib("khepri/include/khepri.hrl").

register(URL, Token) ->
    Data = #{
        url => URL,
        api_token => Token,
        created_at => os:system_time(millisecond)
    },
    khepri:put([<<"yammr">>, <<"upstreams">>, <<"ssh">>, next_id()], Data).

-spec unregister(pos_integer) -> ok.
unregister(Id) ->
    khepri:delete([<<"yammr">>, <<"upstreams">>, <<"ssh">>, Id]).

list() ->
    khepri:get_many([<<"yammr">>, <<"upstreams">>, <<"ssh">>, ?KHEPRI_WILDCARD_STAR]).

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
