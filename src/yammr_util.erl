-module(yammr_util).

-export([rand_token/0]).
-export([reply_json/3]).
-export([public_url/0]).

%% The externally visible base URL ([server] public_url), without a trailing
%% slash, or `undefined' when unset. Set it when a TLS-terminating reverse
%% proxy sits in front, since the listener then only ever sees plain HTTP.
-spec public_url() -> binary() | undefined.
public_url() ->
    case yammr_config:get([server, public_url]) of
        {ok, Url} when is_binary(Url) -> string:trim(Url, trailing, "/");
        _ -> undefined
    end.

% Create a strong random token
rand_token() ->
    base64:encode(crypto:strong_rand_bytes(32), #{mode => urlsafe, padding => false}).

reply_json(bad_gateway, Msg, Req) ->
    Headers = #{<<"content-type">> => <<"application/json">>},
    Body = json:encode(Msg),
    cowboy_req:reply(502, Headers, Body, Req);
reply_json(timeout, Msg, Req) ->
    Headers = #{<<"content-type">> => <<"application/json">>},
    Body = json:encode(Msg),
    cowboy_req:reply(504, Headers, Body, Req);
reply_json(unauthorized, Msg, Req) ->
    Headers = #{<<"content-type">> => <<"application/json">>},
    Body = json:encode(Msg),
    cowboy_req:reply(401, Headers, Body, Req).
