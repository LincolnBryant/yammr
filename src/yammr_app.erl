-module(yammr_app).
-behaviour(application).

-export([start/2, stop/1]).

-define(DEFAULT_CONFIG_PATH, "/etc/yammr/config.toml").
-include("yammr_defaults.hrl").

start(_StartType, _StartArgs) ->
    % Get config path and start the config server
    ConfigPath = os:getenv("YAMMR_CONFIG_PATH", ?DEFAULT_CONFIG_PATH),
    % Early abort if the config file isn't found
    case filelib:is_file(ConfigPath) of
        false ->
            logger:error(
                "Configuration file MISSING! Either define YAMMR_CONFIG_PATH in the path or use the default path"
            ),
            {error, missing_config};
        true ->
            {ok, SupPid} = yammr_sup:start_link(ConfigPath),
            % Start Khepri DB
            start_khepri(),
            % Set up the web server
            Dispatch = cowboy_router:compile([
                {'_',
                    proxy_config() ++
                        oidc_config() ++
                        yammr_ui:routes()}
            ]),
            start_clear(Dispatch),
            start_tls(Dispatch),
            % Finally reutnr the supervisor's Pid
            {ok, SupPid}
    end.

stop(_State) ->
    % Dismantle the Cowboy listeners
    cowboy:stop_listener(yammr_proxy),
    cowboy:stop_listener(yammr_proxy_tls),
    ok.

%% internal functions
oidc_config() ->
    maybe
        {ok, OIDCCfg} ?= yammr_config:get([oidc]),
        {ok, ClientId} ?= maps:find(<<"client_id">>, OIDCCfg),
        {ok, ClientSecret} ?= maps:find(<<"client_secret">>, OIDCCfg),
        {ok, ClientRedirectURI} ?= maps:find(<<"client_redirect_uri">>, OIDCCfg),
        Scopes = maps:get(<<"scopes">>, OIDCCfg, ?DEFAULT_OIDC_SCOPES),
        AuthOpts = #{
            client_id => ClientId,
            client_secret => ClientSecret,
            client_redirect_uri => ClientRedirectURI,
            scopes => Scopes
        },
        [
            {"/yammr/auth/login", yammr_auth_handler, AuthOpts#{action => login}},
            {"/yammr/auth/callback", yammr_auth_handler, AuthOpts#{action => callback}},
            {"/yammr/auth/logout", yammr_auth_handler, AuthOpts#{action => logout}}
        ]
    else
        {error, not_found} ->
            logger:warning("static proxy disabled, missing [oidc] section in config"),
            [];
        error ->
            logger:warning(
                "static proxy disabled, missing one or more of: [host, port, api_token]"
            ),
            []
    end.

proxy_config() ->
    maybe
        {ok, UpCfg} ?= yammr_config:get([upstream]),
        {ok, UpHostBin} ?= maps:find(<<"host">>, UpCfg),
        {ok, UpPort} ?= maps:find(<<"port">>, UpCfg),
        {ok, UpTokenBin} ?= maps:find(<<"api_token">>, UpCfg),
        [
            {"/v1/[...]", yammr_oai_proxy, #{
                up_host => binary_to_list(UpHostBin),
                up_port => UpPort,
                up_token => binary_to_list(UpTokenBin)
            }}
        ]
    else
        {error, not_found} ->
            logger:warning(
                "static proxy disabled, missing [upstream] section in config"
            ),
            [];
        error ->
            logger:warning(
                "static proxy disabled, missing one or more of: [host, port, api_token]"
            ),
            []
    end.

start_khepri() ->
    maybe
        {ok, ServerCfg} ?= yammr_config:get([server]),
        {ok, Db2Path} ?= maps:find(<<"db2_path">>, ServerCfg),
        khepri:start(binary_to_list(Db2Path))
    else
        {error, not_found} ->
            logger:warning("Khepri disabled, missing [server] section in config"),
            {error, missing_config};
        error ->
            logger:warning("Khepri disabled, missing [db2_path]"),
            {error, missing_config}
    end.

listener_opts(Dispatch) ->
    #{
        env => #{dispatch => Dispatch},
        idle_timeout => ?DEFAULT_COWBOY_IDLE_TIMEOUT,
        reset_idle_timeout_on_send => true
    }.

start_clear(Dispatch) ->
    maybe
        {ok, ServerCfg} ?= yammr_config:get([server]),
        {ok, HttpPort} ?= maps:find(<<"http_port">>, ServerCfg),
        ListenerOpts = listener_opts(Dispatch),
        cowboy:start_clear(yammr_proxy, [{port, HttpPort}], ListenerOpts)
    else
        {error, not_found} ->
            logger:warning("http server disabled, missing [server] section in config"),
            {error, missing_config};
        error ->
            logger:warning("http disabled, missing [http_port]"),
            {error, missing_config}
    end.

start_tls(Dispatch) ->
    maybe
        {ok, ServerCfg} ?= yammr_config:get([server]),
        {ok, TlsCert} ?= maps:find(<<"cert_path">>, ServerCfg),
        {ok, TlsKey} ?= maps:find(<<"key_path">>, ServerCfg),
        {ok, HttpsPort} ?= maps:find(<<"https_port">>, ServerCfg),
        TlsOpts = [
            {port, HttpsPort},
            {certfile, binary_to_list(TlsCert)},
            {keyfile, binary_to_list(TlsKey)},
            {versions, ['tlsv1.2', 'tlsv1.3']}
        ],
        %% If the user asks for TLS, and we fail to start it then crash
        ListenerOpts = listener_opts(Dispatch),
        cowboy:start_tls(yammr_proxy_tls, TlsOpts, ListenerOpts)
    else
        {error, not_found} ->
            logger:warning("https server disabled, missing [server] section in config"),
            {error, missing_config};
        error ->
            logger:warning(
                "https listener disabled, missing one of: [cert_path, key_path, https_port]"
            ),
            {error, missing_config}
    end.
