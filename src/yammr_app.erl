-module(yammr_app).
-behaviour(application).

-export([start/2, stop/1]).

start(_StartType, _StartArgs) ->
    ConfigPath = os:getenv("YAMMR_CONFIG_PATH", "/etc/yammr/config.toml"),
    {ok, SupPid} = yammr_sup:start_link(ConfigPath),

    {ok, YammrPort} = yammr_config:get([server, port]),

    % Configure
    % Compile the routes into a opaque dispatch rules
    Dispatch = cowboy_router:compile([{'_', proxy_config() ++ oidc_config() ++ yammr_ui:routes()}]),
    {ok, _} = cowboy:start_clear(yammr_proxy, [{port, YammrPort}], #{
        env => #{dispatch => Dispatch}
    }),
    ok = maybe_start_tls(Dispatch),
    %% Return our own supervisor, not the listener: the application
    %% controller shuts down the pid returned here, and the listener belongs
    %% to ranch, which ignores that request and leaves shutdown hanging.
    {ok, SupPid}.

stop(_State) ->
    _ = cowboy:stop_listener(yammr_proxy),
    _ = cowboy:stop_listener(yammr_proxy_tls),
    ok.

%% internal functions
oidc_config() ->
    {ok, ClientId} = yammr_config:get([oidc, client_id]),
    {ok, ClientSecret} = yammr_config:get([oidc, client_secret]),
    {ok, ClientRedirectURI} = yammr_config:get([oidc, client_redirect_uri]),
    AuthOpts = #{
        client_id => ClientId,
        client_secret => ClientSecret,
        client_redirect_uri => ClientRedirectURI,
        scopes => oidc_scopes()
    },
    [
        {"/yammr/auth/login", yammr_auth_handler, AuthOpts#{action => login}},
        {"/yammr/auth/callback", yammr_auth_handler, AuthOpts#{action => callback}},
        {"/yammr/auth/logout", yammr_auth_handler, AuthOpts#{action => logout}}
    ].

%% [oidc] scopes is optional. Some IdPs reject scopes they do not know
%% (offline_access is not universal), so it can be narrowed in config.
oidc_scopes() ->
    case yammr_config:get([oidc, scopes]) of
        {ok, Scopes} when is_list(Scopes) -> Scopes;
        _ -> [<<"openid">>, <<"profile">>, <<"email">>, <<"offline_access">>]
    end.

proxy_config() ->
    {ok, UpHost} = yammr_config:get([upstream, host]),
    {ok, UpPort} = yammr_config:get([upstream, port]),
    {ok, UpToken} = yammr_config:get([upstream, api_token]),
    [
        {"/v1/[...]", yammr_oai_proxy, #{
            up_host => binary_to_list(UpHost),
            up_port => UpPort,
            up_token => binary_to_list(UpToken),
            up_timeout => upstream_timeout()
        }}
    ].

%% [upstream] response_timeout_ms is optional: one limit, in milliseconds,
%% for each wait on the upstream. Unset keeps the built-in defaults.
upstream_timeout() ->
    case yammr_config:get([upstream, response_timeout_ms]) of
        {ok, Ms} when is_integer(Ms), Ms > 0 -> Ms;
        _ -> default
    end.

%% TLS listener is opt-in: only when both [server] cert and key are set.
%% Missing (or half-set) keys mean plain HTTP only, same as before.
maybe_start_tls(Dispatch) ->
    maybe
        {ok, Cert} ?= yammr_config:get([server, cert_path]),
        {ok, Key} ?= yammr_config:get([server, key_path]),
        {ok, Port} ?= yammr_config:get([server, tls_port]),
        TLSOpts = [
            {port, Port},
            {certfile, binary_to_list(Cert)},
            {keyfile, binary_to_list(Key)},
            {versions, ['tlsv1.2', 'tlsv1.3']}
        ],
        %% If the user asks for TLS, and we fail to start it then crash
        {ok, _} = cowboy:start_tls(yammr_proxy_tls, TLSOpts, #{
            env => #{dispatch => Dispatch}
        }),
        ok
    else
        {error, not_found} ->
            logger:warning(
                "yammr: TLS listener disabled, missing [server] keys: ~p; serving plain HTTP only",
                [missing_tls_keys()]
            ),
            ok
    end.

%% Which of the all-or-nothing TLS keys are unset (for the boot log).
missing_tls_keys() ->
    [
        K
     || K <- [cert_path, key_path, tls_port], yammr_config:get([server, K]) =:= {error, not_found}
    ].
