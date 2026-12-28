-module(yammr_access_key).
% Same API as yammr_tokens
-export([generate/1, generate/2, lookup/1, verify/1, revoke/1, list_all/0]).

-include_lib("khepri/include/khepri.hrl").

%-type user() :: binary().
%-type token_info() :: #{ prefix := binary(), created := integer() }.

-define(PREFIX, <<"yak_">>).
-define(BY_USER, [<<"yammr">>, <<"token">>, <<"by_user">>]).
-define(BY_HASH, [<<"yammr">>, <<"token">>, <<"by_hash">>]).
% Roughly a year, excluding leap years
-define(TOKEN_TTL, 31536000).

generate(User) ->
    generate(User, User).

generate(User, Name) ->
    Secret = <<?PREFIX/binary, (yammr_util:rand_token())/binary>>,
    Hash = crypto:hash(sha256, Secret),
    % Eventually want tthis to be millisecond -- but match the existing API now
    Created = erlang:system_time(second),
    TTL = ?TOKEN_TTL,
    % Revoke any existing code
    revoke(User),
    % Create new
    khepri:transaction(
        fun() ->
            khepri_tx:put(?BY_HASH ++ [Hash], #{<<"user">> => User}),
            khepri_tx:put(?BY_USER ++ [User], #{
                <<"prefix">> => ?PREFIX,
                <<"hash">> => Hash,
                <<"created_at">> => Created,
                <<"expires_in">> => TTL,
                <<"name">> => Name
            })
        end,
        rw
    ),
    {ok, #{<<"secret">> => Secret, <<"created_at">> => Created, <<"expires_in">> => TTL}}.

lookup(User) ->
    case khepri:get_or(?BY_USER ++ [User], none) of
        {ok, none} ->
            none;
        {ok, Result} ->
            {ok, Result}
    end.

verify(Secret) ->
    case khepri:get(?BY_HASH ++ [crypto:hash(sha256, Secret)]) of
        {ok, #{<<"user">> := User}} -> {ok, User};
        _ -> {error, no_match}
    end.

revoke(User) ->
    khepri:transaction(
        fun() ->
            case khepri_tx:get(?BY_USER ++ [User]) of
                {error, {khepri, node_not_found, _Details}} ->
                    ok;
                {ok, #{<<"hash">> := Hash}} ->
                    khepri_tx:delete(?BY_HASH ++ [Hash]),
                    khepri_tx:delete(?BY_USER ++ [User])
            end
        end,
        rw
    ),
    ok.

%% List all token holders. Each entry is a map with `name', `email', and
%% `created' (Unix seconds). Old tokens that predate the <<"name">> key
%% default to the user's email. Intended for the /who page.
list_all() ->
    case khepri:get_many(?BY_USER ++ [?KHEPRI_WILDCARD_STAR]) of
        {ok, Entries} when is_map(Entries) ->
            lists:map(
                fun({Path, Map}) ->
                    User = lists:last(Path),
                    #{
                        name => maps:get(<<"name">>, Map, User),
                        email => User,
                        created => maps:get(<<"created_at">>, Map, 0)
                    }
                end,
                maps:to_list(Entries)
            );
        {error, _} ->
            []
    end.
