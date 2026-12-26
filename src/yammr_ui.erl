%% Web UI: server-rendered HTML (erlydtl) with htmx 4 for in-place updates.
%%
%% Two kinds of response come out of here:
%%   * a page      - full document, rendered from a template that extends layout.dtl
%%   * a fragment  - one region of the dashboard that htmx swaps in place
%% Both are plain HTML; the browser never sees JSON. Template variables must be
%% binaries (or maps/lists of binaries): erlydtl escapes every value on output.
%%
%% The Connect card's per-harness steps and snippets are templates too, one per
%% tab under priv/ui/templates/harness/; this module only knows the tab ids.
-module(yammr_ui).
-behaviour(cowboy_handler).

-export([routes/0, init/2]).

-include("yammr_access_key.hrl").

routes() ->
    [
        {"/", ?MODULE, login},
        {"/dashboard", ?MODULE, dashboard},
        %% fragments
        {"/dashboard/token", ?MODULE, token},
        {"/dashboard/connect/:harness", ?MODULE, connect},
        %% htmx, stylesheet, fonts
        {"/ui/[...]", cowboy_static,
            {priv_dir, yammr, "ui/static", [{mimetypes, cow_mimetypes, all}]}}
    ].

init(Req0, login) ->
    {ok, login(Req0), login};
init(Req0, Page) ->
    Req =
        case yammr_session:current(Req0) of
            {ok, User} -> handle(Page, cowboy_req:method(Req0), User, Req0);
            none -> signed_out(Req0)
        end,
    {ok, Req, Page}.

login(Req) ->
    case yammr_session:current(Req) of
        {ok, _User} ->
            redirect(<<"/dashboard">>, Req);
        none ->
            Qs = maps:from_list(cowboy_req:parse_qs(Req)),
            render(
                login_dtl,
                #{
                    error => maps:is_key(<<"error">>, Qs),
                    expired => maps:is_key(<<"expired">>, Qs),
                    version => version()
                },
                Req
            )
    end.

%% No session. A full-page request goes to the login page; an htmx request
%% gets HX-Redirect so the whole tab navigates instead of swapping a fragment.
signed_out(Req) ->
    case cowboy_req:header(<<"hx-request">>, Req) of
        <<"true">> -> cowboy_req:reply(401, #{<<"hx-redirect">> => <<"/?expired=1">>}, Req);
        _ -> redirect(<<"/">>, Req)
    end.

handle(dashboard, <<"GET">>, User, Req) ->
    Vars = lists:foldl(
             fun maps:merge/2, 
             page(dashboard, User), 
             [token_vars(User), connect_vars(<<"curl">>, Req), #{}]
        ),
    render(dashboard_dtl, Vars, Req);
%% --- fragments -------------------------------------------------------------

%% Token panel: POST generates (response shows the secret once), DELETE revokes.
handle(token, <<"POST">>, #{email := Email} = User, Req) ->
    % TODO: How do we ensure the email isn't being impersonated?
    Tag = binary:encode_hex(crypto:strong_rand_bytes(5)),
    {ok, Result} = yammr_access_key:generate(Email, Tag),
    #{<<"secret">> := Secret} = Result,
    render(token_panel_dtl, (token_vars(User))#{secret => Secret}, Req);
handle(token, <<"DELETE">>, #{email := Email} = User, Req) ->
    {_, Tag} = lists:keyfind(<<"tag">>, 1, cowboy_req:parse_qs(Req)),
    ok = yammr_access_key:revoke(Email, Tag),
    render(token_panel_dtl, token_vars(User), Req);
%% Connect card: one tab's worth of instructions.
handle(connect, <<"GET">>, _User, Req) ->
    Harness = cowboy_req:binding(harness, Req),
    case lists:keymember(Harness, 1, harnesses()) of
        true -> render(connect_dtl, connect_vars(Harness, Req), Req);
        false -> cowboy_req:reply(404, Req)
    end;
handle(_Page, _Method, _User, Req) ->
    cowboy_req:reply(405, Req).

%% What every signed-in page gets; `active` highlights the sidebar entry.
page(Active, User) ->
    #{active => atom_to_binary(Active), user => User, version => version()}.

token_vars(#{ email := Email }) -> 
    F = 
        fun(Path, Values, Acc) ->
            % Key of the shape
            % [<<"yammr">>,<<"token">>,<<"by_user">>,Email,Tag]
            {_Prefix, [Email, Tag]} = lists:split(length(?BY_USER), Path),
            % Val contains some but not necessarily all of the values
            Created = maps:get(<<"created">>, Values, 0),
            Expires = maps:get(<<"expires">>, Values, 0),
            LastUsed = maps:get(<<"last_used">>, Values, 0),
            ValMap = #{
                <<"tag">> => Tag,
                <<"created">> => rfc3339(Created),
                <<"expires">> => rfc3339(Expires),
                <<"last_used">> => rfc3339(LastUsed)
            },
            [ ValMap | Acc ]
        end,
    % Initial shape from yammr_access_key:lookup/1 is a map where each key is
    % the "path" (?BY_USER ++ UserName ++ Tag) 
    Keys = yammr_access_key:lookup(Email),
    % Fold over them
    SpiffyKeyList = maps:fold(F, [], Keys),
    #{ <<"keys">> => SpiffyKeyList }.


%% Connect card showing one harness's tab. The steps and snippet come from
%% harness/<id>.dtl via connect.dtl; we only supply what they interpolate.
connect_vars(Active, Req) ->
    #{
        harness => Active,
        base_url => base_url(Req),
        model => snippet_model(),
        tabs => [#{id => Id, label => Label} || {Id, Label} <- harnesses()]
    }.

%% Tabs on the Connect card, in order: {id, label}. Adding one means a new
%% priv/ui/templates/harness/<id>.dtl and a branch in connect.dtl.
%% curl is the real one; the rest are mocked up.
harnesses() ->
    [
        {<<"curl">>, <<"curl">>},
        {<<"python">>, <<"Python">>},
        {<<"opencode">>, <<"OpenCode">>},
        {<<"codex">>, <<"Codex CLI">>},
        {<<"cursor">>, <<"Cursor">>}
    ].

%% [server] public_url + /v1 when set; otherwise Scheme://host[:port]/v1 as
%% the browser reached us.
base_url(Req) ->
    case yammr_util:public_url() of
        undefined ->
            iolist_to_binary(
                cowboy_req:uri(Req, #{path => <<"/v1">>, qs => undefined, fragment => undefined})
            );
        Url ->
            <<Url/binary, "/v1">>
    end.

%% Model name shown in the Connect snippets: [upstream] model when set.
snippet_model() ->
    case yammr_config:get([upstream, model]) of
        {ok, Model} when is_binary(Model) -> Model;
        _ -> <<"qwen3.8-27b">>
    end.

rfc3339(Seconds) ->
    list_to_binary(calendar:system_time_to_rfc3339(Seconds, [{unit, second}, {offset, "Z"}])).

version() ->
    {ok, Vsn} = application:get_key(yammr, vsn),
    list_to_binary(Vsn).

redirect(Location, Req) ->
    cowboy_req:reply(302, #{<<"location">> => Location}, Req).

render(Template, Vars, Req) ->
    {ok, Html} = Template:render(Vars),
    cowboy_req:reply(200, #{<<"content-type">> => <<"text/html; charset=utf-8">>}, Html, Req).
