-module(yammr_tokens2).
-export([generate/1, list/1, verify/1, revoke/2]).

-include_lib("khepri/include/khepri.hrl").

%-type user() :: binary().
%-type token_info() :: #{ prefix := binary(), created := integer() }.

-define(PREFIX, <<"yam_">>).
-define(BY_USER, [<<"yammr">>, <<"tokens">>, <<"by_user">>]).
-define(BY_HASH, [<<"yammr">>, <<"tokens">>, <<"by_hash">>]).
% Roughly a year, excluding leap years
-define(TOKEN_TTL, 31536000).

generate(User) ->
    Secret = <<?PREFIX/binary, (yammr_util:rand_token())/binary>>,
    Hash = crypto:hash(sha256, Secret),
    Created = erlang:system_time(millisecond),
    TTL = ?TOKEN_TTL,
    khepri:transaction(
        fun() ->
            khepri_tx:put(?BY_HASH ++ [Hash], #{<<"user">> => User}),
            khepri_tx:put(?BY_USER ++ [User, Hash], #{
                <<"created_at">> => Created, <<"expires_in">> => TTL
            })
        end,
        rw
    ),
    {ok, #{<<"secret">> => Secret, <<"created_at">> => Created, <<"expires_in">> => TTL}}.

list(User) ->
    khepri:get_many([<<"yammr">>, <<"tokens">>, <<"by_user">>, User, ?KHEPRI_WILDCARD_STAR]).

verify(Secret) ->
    case khepri:get(?BY_HASH ++ [crypto:hash(sha256, Secret)]) of
        {ok, #{<<"user">> := User}} -> {ok, User};
        _ -> {error, no_match}
    end.

revoke(User, Hash) ->
    khepri:transaction(
        fun() ->
            khepri_tx:delete(?BY_HASH ++ [Hash]),
            khepri_tx:delete(?BY_USER ++ [User, Hash])
        end,
        rw
    ).
