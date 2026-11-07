-module(yammr_app).
-behaviour(application).

-export([start/2, stop/1, init/2]).

start(_StartType, _StartArgs) ->
    ConfigPath = os:getenv("YAMMR_CONFIG_PATH", "/etc/yammr/config.toml"),
    yammr_sup:start_link(ConfigPath),

    {ok, HttpPort} = yammr_config:get([server, port]),
    Dispatch = cowboy_router:compile([{'_', proxy_config() ++ oidc_config() ++ yammr_ui:routes()}]),

    case tls_config() of 
        not_found ->
            logger:error("Could not start yammr: HTTPS certificate, private key, or TLS port left unspecified!"),
            {error, tls_not_configured};
        {ok, #{cert := Cert, key := Key, port := TlsPort}} -> 
            start_tls(TlsPort, Cert, Key, Dispatch),
            start_http_redirect(HttpPort, TlsPort),
            {ok, self()}
    end.

stop(_State) ->
    ok.

%% internal functions
oidc_config() ->
    {ok, ClientId} = yammr_config:get([oidc, client_id]),
    {ok, ClientSecret} = yammr_config:get([oidc, client_secret]),
    {ok, ClientRedirectURI} = yammr_config:get([oidc, client_redirect_uri]),
    AuthOpts = #{
        client_id => ClientId,
        client_secret => ClientSecret,
        client_redirect_uri => ClientRedirectURI
    },
    [
        {"/yammr/auth/login", yammr_auth_handler, AuthOpts#{action => login}},
        {"/yammr/auth/callback", yammr_auth_handler, AuthOpts#{action => callback}},
        {"/yammr/auth/logout", yammr_auth_handler, AuthOpts#{action => logout}}
    ].

proxy_config() ->
    {ok, UpHost} = yammr_config:get([upstream, host]),
    {ok, UpPort} = yammr_config:get([upstream, port]),
    {ok, UpToken} = yammr_config:get([upstream, api_token]),
    [
        {"/v1/[...]", yammr_oai_proxy, #{
            up_host => binary_to_list(UpHost),
            up_port => UpPort,
            up_token => binary_to_list(UpToken)
        }}
    ].

tls_config() ->
    maybe
        {ok, Cert} ?= yammr_config:get([server, cert_path]),
        {ok, Key} ?= yammr_config:get([server, key_path]),
        {ok, Port} ?= yammr_config:get([server, tls_port]),
        {ok, #{cert => Cert, key => Key, port => Port}}
    else
        {error, not_found} -> not_found
    end.

start_tls(Port, Cert, Key, Dispatch) ->
    TLSOpts = [
        {port, Port},
        {certfile, binary_to_list(Cert)},
        {keyfile, binary_to_list(Key)},
        {versions, ['tlsv1.2', 'tlsv1.3']}
    ],
    {ok, _} = cowboy:start_tls(yammr_proxy_tls, TLSOpts, #{env => #{dispatch => Dispatch}}),
    ok.

start_http_redirect(HttpPort, TlsPort) ->
    RedirectDispatch = cowboy_router:compile([
        {'_', [{'_', ?MODULE, #{action => redirect, tls_port => TlsPort}}]}
    ]),
    {ok, _} = cowboy:start_clear(yammr_proxy_redirect, [{port, HttpPort}], #{env => #{dispatch => RedirectDispatch}}),
    ok.

init(Req0, #{action := redirect, tls_port := TlsPort}) ->
    {Host, Req1} = cowboy_req:host(Req0),
    {Path, Req2} = cowboy_req:path(Req1),
    {Qs, Req3} = cowboy_req:qs(Req2),
    Location = iolist_to_binary([
        "https://", Host, ":", integer_to_binary(TlsPort), Path, Qs
    ]),
    Req = cowboy_req:reply(308, #{<<"location">> => Location}, Req3),
    {ok, Req, #{}}.
