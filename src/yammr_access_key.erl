-module(yammr_access_key).
% Same API as yammr_tokens
-export([generate/2, lookup/1, verify/1, revoke/2]).

-include_lib("khepri/include/khepri.hrl").
-include("yammr_defaults.hrl").
-include("yammr_access_key.hrl").

%-type user() :: binary().
%-type token_info() :: #{ prefix := binary(), created := integer() }.

generate(User, Tag) ->
    % Revoke any existing key
    % revoke(User),
    % Eventually want this to be millisecond -- but match the existing API now
    Secret = <<?PREFIX/binary, (yammr_util:rand_token())/binary>>,
    Hash = crypto:hash(sha256, Secret),
    Created = erlang:system_time(second),
    Expires = Created + ?DEFAULT_ACCESS_KEY_TTL,
    % Create new
    {ok, ok} = khepri:transaction(
        fun() ->
            khepri_tx:put(?BY_HASH ++ [Hash], #{<<"user">> => User, <<"tag">> => Tag}),
            khepri_tx:put(?BY_USER ++ [User] ++ [Tag], #{
                <<"hash">> => Hash,
                <<"created">> => Created,
                <<"expires">> => Expires
            })
        end,
        rw
    ),
    {ok, #{<<"secret">> => Secret, <<"created">> => Created, <<"expires">> => Expires}}.

lookup(User) ->
    {ok, Result} = khepri:get_many(?BY_USER ++ [User, ?KHEPRI_WILDCARD_STAR]),
    Result.

verify(Secret) ->
    case khepri:get(?BY_HASH ++ [crypto:hash(sha256, Secret)]) of
        {ok, #{<<"user">> := User}} -> {ok, User};
        _ -> {error, no_match}
    end.

revoke(User, Tag) ->
    khepri:transaction(
        fun() ->
            case khepri_tx:get_or(?BY_USER ++ [User, Tag], none) of
                {ok, none} ->
                    ok;
                {ok, #{<<"hash">> := Hash}} ->
                    khepri_tx:delete(?BY_HASH ++ [Hash]),
                    khepri_tx:delete(?BY_USER ++ [User, Tag])
            end
        end,
        rw
    ),
    ok.
