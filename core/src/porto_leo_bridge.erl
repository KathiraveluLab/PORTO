-module(porto_leo_bridge).
-behaviour(gen_server).

-export([start_link/0, start_link_isolated/0, stop/1,
         verify_proof/1, verify_proof/2,
         verify_workload/0, verify_workload/1,
         verify_allocation/4, verify_allocation/5,
         verify_quota/3, verify_quota/4,
         verify_eligibility/3, verify_eligibility/4]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2, code_change/3]).

%% Starts the shared named bridge used by the root supervision tree and examples.
start_link() ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [undefined], []).

%% Starts an unregistered, dedicated bridge linked to the calling actor (1:1 topology).
start_link_isolated() ->
    Owner = self(),
    gen_server:start_link(?MODULE, [Owner], []).

stop(BridgePid) ->
    gen_server:stop(BridgePid).

verify_proof(StateData) ->
    verify_proof(?MODULE, StateData).

verify_proof(Server, StateData) ->
    gen_server:call(Server, {verify_proof, StateData}, infinity).

%% Executes the isolated Rust CPU-bound workload proxy through an OS Port.
%% Used by porto_benchmark to measure full actor-to-bridge-to-port overhead.
verify_workload() ->
    verify_workload(?MODULE).

verify_workload(Server) ->
    gen_server:call(Server, verify_workload, infinity).

%% Hashes the ParticipantId using SHA-256, truncates to 128 bits,
%% and submits an allocation fairness proof to the Leo circuit.
verify_allocation(ParticipantId, Allocation, TotalPool, MinShare) ->
    verify_allocation(?MODULE, ParticipantId, Allocation, TotalPool, MinShare).

verify_allocation(Server, ParticipantId, Allocation, TotalPool, MinShare) ->
    <<Hash:128, _/binary>> = crypto:hash(sha256, term_to_binary(ParticipantId)),
    gen_server:call(Server,
        {verify_allocation, Allocation, Hash, TotalPool, MinShare},
        infinity).

%% Proves that an organisation's resource usage did not exceed its quota.
%% Usage is kept private; only the quota ceiling is public.
verify_quota(ParticipantId, Usage, Quota) ->
    verify_quota(?MODULE, ParticipantId, Usage, Quota).

verify_quota(Server, ParticipantId, Usage, Quota) ->
    <<Hash:128, _/binary>> = crypto:hash(sha256, term_to_binary(ParticipantId)),
    gen_server:call(Server,
        {verify_quota, Usage, Hash, Quota},
        infinity).

%% Proves an applicant's eligibility score meets a public threshold
%% for access to a public digital service. Score stays private.
verify_eligibility(ApplicantId, Score, Threshold) ->
    verify_eligibility(?MODULE, ApplicantId, Score, Threshold).

verify_eligibility(Server, ApplicantId, Score, Threshold) ->
    <<Hash:128, _/binary>> = crypto:hash(sha256, term_to_binary(ApplicantId)),
    gen_server:call(Server,
        {verify_eligibility, Score, Hash, Threshold},
        infinity).

init([]) ->
    init([undefined]);
init([Owner]) ->
    process_flag(trap_exit, true),
    io:format("Initializing PORTO Leo Bridge...~n"),
    {ok, #{owner => Owner, pending_verifications => #{}, port_outputs => #{}}}.

handle_call({verify_proof, StateData}, From, State = #{pending_verifications := Pending}) ->
    io:format("Delegating zero-knowledge proof generation to Leo for state: ~p~n", [StateData]),
    ParsedId = extract_id(StateData),
    Payload = integer_to_list(ParsedId) ++ "u32",
    Port = build_cmd("main", Payload, "../circuits"),
    NewPending = maps:put(Port, From, Pending),
    {noreply, State#{pending_verifications => NewPending}};

handle_call(verify_workload, From, State = #{pending_verifications := Pending}) ->
    Dir = resolve_path("../circuits"),
    Exe = filename:absname(filename:join(Dir, workload_binary_name())),
    Port = erlang:open_port({spawn_executable, Exe}, [{cd, Dir}, stream, exit_status, binary]),
    NewPending = maps:put(Port, From, Pending),
    {noreply, State#{pending_verifications => NewPending}};

handle_call({verify_allocation, Allocation, Hash, TotalPool, MinShare}, From,
            State = #{pending_verifications := Pending}) ->
    Inputs = integer_to_list(Allocation)  ++ "u32 "
        ++ integer_to_list(Hash)        ++ "u128 "
        ++ integer_to_list(TotalPool)   ++ "u32 "
        ++ integer_to_list(MinShare)    ++ "u32",
    Port = build_cmd("verify_allocation", Inputs, "../examples/equitable_allocation/circuits"),
    NewPending = maps:put(Port, From, Pending),
    {noreply, State#{pending_verifications => NewPending}};

handle_call({verify_quota, Usage, Hash, Quota}, From,
            State = #{pending_verifications := Pending}) ->
    Inputs = integer_to_list(Usage)  ++ "u32 "
        ++ integer_to_list(Hash)   ++ "u128 "
        ++ integer_to_list(Quota)  ++ "u32",
    Port = build_cmd("verify_quota", Inputs, "../examples/sustainability_quota/circuits"),
    NewPending = maps:put(Port, From, Pending),
    {noreply, State#{pending_verifications => NewPending}};

handle_call({verify_eligibility, Score, Hash, Threshold}, From,
            State = #{pending_verifications := Pending}) ->
    Inputs = integer_to_list(Score)     ++ "u32 "
        ++ integer_to_list(Hash)      ++ "u128 "
        ++ integer_to_list(Threshold) ++ "u32",
    Port = build_cmd("verify_eligibility", Inputs, "../examples/service_eligibility/circuits"),
    NewPending = maps:put(Port, From, Pending),
    {noreply, State#{pending_verifications => NewPending}};

handle_call(_Request, _From, State) ->
    {reply, ignored, State}.

handle_cast(_Msg, State) ->
    {noreply, State}.

%% Capture and accumulate streamed stdout from the Leo OS process
handle_info({Port, {data, Data}}, State) ->
    io:format("Leo Execution Output: ~s~n", [Data]),
    Outputs = maps:get(port_outputs, State, #{}),
    Prev = maps:get(Port, Outputs, <<>>),
    BinData = case is_binary(Data) of
        true -> Data;
        false -> iolist_to_binary(Data)
    end,
    {noreply, State#{port_outputs => maps:put(Port, <<Prev/binary, BinData/binary>>, Outputs)}};

%% Capture the termination status of the OS process and report the cryptographic truth
handle_info({Port, {exit_status, Status}}, State = #{pending_verifications := Pending}) ->
    Outputs = maps:get(port_outputs, State, #{}),
    RemainingOutputs = maps:remove(Port, Outputs),
    case maps:take(Port, Pending) of
        {From, RemainingPending} ->
            Reply = case Status of
                0 -> {ok, valid_proof};
                _ -> {error, invalid_proof}
            end,
            gen_server:reply(From, Reply),
            {noreply, update_state(State, RemainingPending, RemainingOutputs)};
        error ->
            {noreply, update_state(State, Pending, RemainingOutputs)}
    end;

%% Shut down dedicated bridge when its owning actor exits to prevent leaks
handle_info({'EXIT', Owner, _Reason}, State = #{owner := Owner}) when is_pid(Owner) ->
    {stop, normal, State};

%% Trap abnormal OS Port EXIT signals so Rust panics never crash the bridge
handle_info({'EXIT', Port, _Reason}, State = #{pending_verifications := Pending}) ->
    Outputs = maps:get(port_outputs, State, #{}),
    RemainingOutputs = maps:remove(Port, Outputs),
    case maps:take(Port, Pending) of
        {From, RemainingPending} ->
            gen_server:reply(From, {error, invalid_proof}),
            {noreply, update_state(State, RemainingPending, RemainingOutputs)};
        error ->
            {noreply, update_state(State, Pending, RemainingOutputs)}
    end;

handle_info(_Info, State) ->
    {noreply, State}.

terminate(_Reason, _State) ->
    ok.

code_change(_OldVsn, State, _Extra) ->
    {ok, State}.

%% Helper to preserve compatibility with tests supplying minimal state maps
update_state(State, Pending, Outputs) ->
    case maps:is_key(port_outputs, State) of
        true  -> State#{pending_verifications => Pending, port_outputs => Outputs};
        false -> State#{pending_verifications => Pending}
    end.

%% Extract integer id via JSX when available, with map fallback for standalone runs
extract_id(StateData) ->
    StructuredData = case code:ensure_loaded(jsx) of
        {module, jsx} ->
            JsonPayload = jsx:encode(StateData),
            jsx:decode(JsonPayload, [return_maps]);
        {error, _} when is_map(StateData) ->
            StateData;
        {error, _} ->
            #{}
    end,
    case maps:find(<<"id">>, StructuredData) of
        {ok, Id} when is_integer(Id) -> Id;
        _ ->
            case maps:find(id, StructuredData) of
                {ok, Id2} when is_integer(Id2) -> Id2;
                _ -> 1
            end
    end.

%% Resolve circuit directory whether started from core/ or repository root
resolve_path(Path) ->
    case filelib:is_dir(Path) of
        true ->
            Path;
        false ->
            Stripped = case Path of
                "../" ++ Rest -> Rest;
                _ -> Path
            end,
            case filelib:is_dir(Stripped) of
                true  -> Stripped;
                false -> Path
            end
    end.

workload_binary_name() ->
    case os:type() of
        {win32, _} -> "heavy_workload.exe";
        _          -> "heavy_workload"
    end.

%% Helper function to construct and execute the Leo CLI command based on runtime configuration
build_cmd(FunctionName, Inputs, CircuitPath) ->
    LeoBin = case application:get_env(core, leo_bin) of
        {ok, B} when is_list(B), B =/= "" -> B;
        _ -> "leo"
    end,
    Mode = case application:get_env(core, leo_mode) of
        {ok, M} -> M;
        _ -> local
    end,
    Command = case Mode of
        live ->
            PrivKey = case application:get_env(core, aleo_private_key) of
                {ok, K} -> K;
                _ -> ""
            end,
            Endpoint = case application:get_env(core, aleo_node_endpoint) of
                {ok, E} -> E;
                _ -> "https://api.explorer.provable.com/v1"
            end,
            LeoBin ++ " execute " ++ FunctionName ++ " " ++ Inputs ++
            " --network testnet --broadcast --private-key " ++ PrivKey ++
            " --endpoint " ++ Endpoint;
        _ ->
            LeoBin ++ " run " ++ FunctionName ++ " " ++ Inputs
    end,
    ResolvedDir = resolve_path(CircuitPath),
    PortCommand = wrap_port_command(Command),
    io:format("PORTO Leo Bridge: spawning: ~s~n", [Command]),
    erlang:open_port({spawn, PortCommand},
                     [{cd, ResolvedDir}, {env, [{"NO_COLOR", "1"}]},
                      stream, exit_status, binary]).

%% On Windows, Leo 4.0.1 requires a redirected stderr handle to avoid
%% Error [ECLI0377004] (failed to enable ansi_support) when spawned by Erlang.
wrap_port_command(Command) ->
    case os:type() of
        {win32, _} ->
            case string:prefix(Command, "cmd /c ") of
                nomatch -> "cmd /c " ++ Command ++ " 2>&1";
                _       -> Command
            end;
        _ ->
            Command
    end.
