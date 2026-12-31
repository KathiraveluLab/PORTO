-module(porto_core_app).
-behaviour(application).

-export([start/2, stop/1, track_resource/1, aggregate_certificate/0]).

%% @doc Dynamically spawns a new managed resource actor
track_resource(ResourceId) ->
    porto_resource_sup:start_resource(ResourceId).

%% @doc Aggregates committed Mnesia micro-states into a verifiable allocation certificate
aggregate_certificate() ->
    porto_certificate:aggregate_from_mnesia().

start(_StartType, _StartArgs) ->
    %% Ensure the mnesia directory exists before attempting to create the schema.
    MnesiaDir = case application:get_env(mnesia, dir) of
        {ok, Dir} -> Dir;
        undefined -> "./data/mnesia"
    end,
    ok = application:set_env(mnesia, dir, MnesiaDir),
    ok = filelib:ensure_dir(filename:join(MnesiaDir, "dummy")),

    %% Establish core memory structure for disaster recovery persistence.
    %% Guard against already_exists on nodes with existing persistent schema.
    case mnesia:create_schema([node()]) of
        ok -> ok;
        {error, {_, {already_exists, _}}} -> ok
    end,
    application:start(mnesia),
    io:format("Mnesia Database Sub-Layer Initialized~n"),

    %% Create persistence table - idempotent on restart.
    case mnesia:create_table(porto_state,
            [{attributes, [id, history]},
             {disc_copies, [node()]}]) of
        {atomic, ok}                   -> ok;
        {aborted, {already_exists, _}} -> ok
    end,

    %% Read HTTP port from sys.config (resolved from $PORT env var at release time),
    %% falling back to 8080 if not configured.
    HttpPort = case application:get_env(core, http_port) of
        {ok, P} when is_integer(P) -> P;
        {ok, P} when is_list(P)    -> list_to_integer(P);
        _                          -> 8080
    end,

    Dispatch = cowboy_router:compile([
        {'_', [
            {"/track", porto_http_handler, [{action, track}]},
            {"/allocate", porto_allocation_http_handler, []}
        ]}
    ]),
    {ok, _} = cowboy:start_clear(porto_http_listener,
        [{port, HttpPort}],
        #{env => #{dispatch => Dispatch}}
    ),
    io:format("Cowboy API Gateway listening on TCP port ~p~n", [HttpPort]),

    porto_core_sup:start_link().

stop(_State) ->
    ok.
