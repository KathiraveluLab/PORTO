-module(porto_benchmark).
-export([run_sync/1, run_porto_async/1, run_leo_sync/1, run_leo_porto_async/1,
         run_fault_recovery/0, run_fault_recovery/1, run_sweep/0, run_sweep/1]).

%% Benchmark Methodology Note:
%% ===========================
%% These benchmarks measure PORTO's orchestration layer overhead -
%% specifically the latency and throughput difference between:
%%   (a) a monolithic synchronous sequencer (Sync baseline), and
%%   (b) PORTO's parallel supervised actor dispatch (Async), traversing
%%       porto_resource_actor -> porto_leo_bridge -> OS Port -> Mnesia.
%%
%% The workload kernel is a native Rust CPU-bound computation
%% (circuits/heavy_workload.rs) that approximates the computational
%% cost of ZK constraint solving without Leo compiler startup overhead.
%%
%% run_fault_recovery/0,1 measures OTP supervisor-tree actor recovery time
%% (crash detection, restart under porto_resource_sup, pg rejoin, and
%% Mnesia state rehydration).

%% Baseline: Monolithic Synchronous Sequencer
%% Executes N proof evaluations sequentially, one at a time.
run_sync(N) ->
    {TimeUs, _} = timer:tc(fun() ->
        loop_sync(N)
    end),
    TimeMs = TimeUs / 1000.0,
    Throughput = case TimeMs of +0.0 -> 0.0; _ -> N / (TimeMs / 1000.0) end,
    io:format("=== SYNC BASELINE (N=~p) ===~nTotal Time: ~p ms~nThroughput: ~p TPS~n",
              [N, TimeMs, Throughput]),
    {TimeMs, Throughput}.

loop_sync(0) -> ok;
loop_sync(N) ->
    run_kernel(),
    loop_sync(N - 1).

%% PORTO Architecture: Supervised Parallel Actor Dispatch
%% Spawns N porto_resource_actor processes under porto_resource_sup and
%% dispatches each task through porto_leo_bridge and Mnesia.
run_porto_async(N) ->
    ok = ensure_orchestrator_started(),
    BatchTag = integer_to_list(erlang:unique_integer([positive])),
    {TimeUs, Pids} = timer:tc(fun() ->
        Parent = self(),
        ActorPids = [begin
            ResId = {bench_workload, BatchTag, I},
            {ok, Pid} = porto_resource_sup:start_resource(ResId),
            spawn(fun() ->
                {ok, valid_proof} = porto_resource_actor:run_workload_sync(Pid),
                Parent ! {done, I}
            end),
            Pid
        end || I <- lists:seq(1, N)],
        wait_async(N),
        ActorPids
    end),
    lists:foreach(fun(Pid) -> try porto_resource_actor:stop(Pid) catch _:_ -> ok end end, Pids),
    TimeMs = TimeUs / 1000.0,
    Throughput = case TimeMs of +0.0 -> 0.0; _ -> N / (TimeMs / 1000.0) end,
    io:format("=== PORTO ASYNC (N=~p) ===~nTotal Time: ~p ms~nThroughput: ~p TPS~n",
              [N, TimeMs, Throughput]),
    {TimeMs, Throughput}.

%% Live Leo compiler benchmarks (End-to-End measurement)
run_leo_sync(N) ->
    {TimeUs, _} = timer:tc(fun() ->
        loop_leo_sync(N)
    end),
    TimeMs = TimeUs / 1000.0,
    Throughput = case TimeMs of +0.0 -> 0.0; _ -> N / (TimeMs / 1000.0) end,
    io:format("=== LEO LIVE SYNC (N=~p) ===~nTotal Time: ~p ms~nThroughput: ~p TPS~n",
              [N, TimeMs, Throughput]),
    {TimeMs, Throughput}.

loop_leo_sync(0) -> ok;
loop_leo_sync(N) ->
    run_leo_command(N),
    loop_leo_sync(N - 1).

run_leo_porto_async(N) ->
    ok = ensure_orchestrator_started(),
    BatchTag = integer_to_list(erlang:unique_integer([positive])),
    {TimeUs, Pids} = timer:tc(fun() ->
        Parent = self(),
        ActorPids = [begin
            ResId = {bench_leo, BatchTag, I},
            {ok, Pid} = porto_resource_sup:start_resource(ResId),
            spawn(fun() ->
                {ok, valid_proof} = porto_resource_actor:report_telemetry_sync(Pid, #{<<"id">> => I}),
                Parent ! {done, I}
            end),
            Pid
        end || I <- lists:seq(1, N)],
        wait_async(N),
        ActorPids
    end),
    lists:foreach(fun(Pid) -> try porto_resource_actor:stop(Pid) catch _:_ -> ok end end, Pids),
    TimeMs = TimeUs / 1000.0,
    Throughput = case TimeMs of +0.0 -> 0.0; _ -> N / (TimeMs / 1000.0) end,
    io:format("=== LEO LIVE ASYNC (N=~p) ===~nTotal Time: ~p ms~nThroughput: ~p TPS~n",
              [N, TimeMs, Throughput]),
    {TimeMs, Throughput}.

%% Fault-Recovery Benchmark (OTP Supervisor Tree Restart Latency)
run_fault_recovery() ->
    run_fault_recovery(10).

run_fault_recovery(Trials) when is_integer(Trials), Trials > 0 ->
    ok = ensure_orchestrator_started(),
    ResId = {bench_recovery, erlang:unique_integer([positive])},
    {ok, InitialPid} = porto_resource_sup:start_resource(ResId),
    {SamplesUs, FinalPid} = run_recovery_trials(Trials, InitialPid, []),
    try porto_resource_actor:stop(FinalPid) catch _:_ -> ok end,
    Sorted = lists:sort(SamplesUs),
    MinMs = hd(Sorted) / 1000.0,
    MaxMs = lists:last(Sorted) / 1000.0,
    MeanMs = (lists:sum(Sorted) / length(Sorted)) / 1000.0,
    MedianMs = lists:nth((length(Sorted) + 1) div 2, Sorted) / 1000.0,
    io:format("=== FAULT RECOVERY (Trials=~p) ===~nMin: ~.3f ms | Median: ~.3f ms | Mean: ~.3f ms | Max: ~.3f ms~n",
              [Trials, MinMs, MedianMs, MeanMs, MaxMs]),
    #{trials    => Trials,
      min_ms    => MinMs,
      median_ms => MedianMs,
      mean_ms   => MeanMs,
      max_ms    => MaxMs}.

run_recovery_trials(0, CurrentPid, Acc) ->
    {lists:reverse(Acc), CurrentPid};
run_recovery_trials(Remaining, CurrentPid, Acc) ->
    ExistingMembers = sets:from_list(pg:get_members(porto_cluster, porto_resources)),
    MRef = erlang:monitor(process, CurrentPid),
    T0 = erlang:monotonic_time(microsecond),
    exit(CurrentPid, constraint_violation),
    receive
        {'DOWN', MRef, process, CurrentPid, _} -> ok
    after 5000 ->
        error(actor_did_not_terminate)
    end,
    NewPid = await_restarted_actor(ExistingMembers, 5000),
    {ok, _} = porto_resource_actor:get_history(NewPid),
    T1 = erlang:monotonic_time(microsecond),
    run_recovery_trials(Remaining - 1, NewPid, [T1 - T0 | Acc]).

await_restarted_actor(ExistingMembers, TimeoutMs) ->
    Deadline = erlang:monotonic_time(millisecond) + TimeoutMs,
    await_restarted_actor_loop(ExistingMembers, Deadline).

await_restarted_actor_loop(ExistingMembers, Deadline) ->
    Members = pg:get_members(porto_cluster, porto_resources),
    NewPids = [P || P <- Members, not sets:is_element(P, ExistingMembers)],
    case NewPids of
        [NewPid | _] ->
            NewPid;
        [] ->
            case erlang:monotonic_time(millisecond) >= Deadline of
                true  -> error(actor_restart_timeout);
                false -> await_restarted_actor_loop(ExistingMembers, Deadline)
            end
    end.

%% Batch sweep matching the paper's evaluation N in {1, 2, 5, 10, 20, 50}
run_sweep() ->
    run_sweep([1, 2, 5, 10, 20, 50]).

run_sweep(BatchSizes) when is_list(BatchSizes) ->
    [begin
        {SyncMs, SyncTps} = run_sync(N),
        {PortoMs, PortoTps} = run_porto_async(N),
        ReductionPct = case SyncMs > 0.0 of
            true  -> ((SyncMs - PortoMs) / SyncMs) * 100.0;
            false -> 0.0
        end,
        Speedup = case PortoMs > 0.0 of
            true  -> SyncMs / PortoMs;
            false -> 0.0
        end,
        io:format("--- N=~p | Latency Reduction: ~.2f% | Speedup: ~.2fx ---~n",
                  [N, ReductionPct, Speedup]),
        #{n => N, sync_ms => SyncMs, sync_tps => SyncTps,
          porto_ms => PortoMs, porto_tps => PortoTps,
          reduction_pct => ReductionPct, speedup => Speedup}
    end || N <- BatchSizes].

%% Ensures Mnesia (with porto_state table) and porto_core_sup are running
ensure_orchestrator_started() ->
    case whereis(porto_core_sup) of
        undefined ->
            MnesiaDir = case application:get_env(mnesia, dir) of
                {ok, Dir} -> Dir;
                undefined -> "./data/mnesia"
            end,
            ok = application:set_env(mnesia, dir, MnesiaDir),
            ok = filelib:ensure_dir(filename:join(MnesiaDir, "dummy")),
            case mnesia:system_info(is_running) of
                yes -> ok;
                _ ->
                    case mnesia:create_schema([node()]) of
                        ok -> ok;
                        {error, {_, {already_exists, _}}} -> ok
                    end,
                    ok = mnesia:start()
            end,
            case mnesia:create_table(porto_state,
                    [{attributes, [id, history]},
                     {disc_copies, [node()]}]) of
                {atomic, ok} -> ok;
                {aborted, {already_exists, _}} -> ok
            end,
            ok = mnesia:wait_for_tables([porto_state], 5000),
            case porto_core_sup:start_link() of
                {ok, _} -> ok;
                {error, {already_started, _}} -> ok
            end;
        _ ->
            ok
    end.

run_leo_command(I) ->
    LeoBin = case application:get_env(core, leo_bin) of
        {ok, B} when is_list(B), B =/= "" -> B;
        _ -> "leo"
    end,
    Command = LeoBin ++ " run main " ++ integer_to_list(I) ++ "u32",
    Dir = resolve_path("../circuits"),
    PortCommand = case os:type() of
        {win32, _} -> "cmd /c " ++ Command ++ " 2>&1";
        _          -> Command
    end,
    Port = erlang:open_port({spawn, PortCommand},
                            [{cd, Dir}, {env, [{"NO_COLOR", "1"}]},
                             stream, exit_status, binary]),
    collect_port(Port).

%% Spawns the benchmark kernel as an isolated OS process and waits for exit.
run_kernel() ->
    Dir = resolve_path("../circuits"),
    Exe = filename:absname(filename:join(Dir, workload_binary_name())),
    Port = erlang:open_port({spawn_executable, Exe},
                            [{cd, Dir}, stream, exit_status, binary]),
    collect_port(Port).

workload_binary_name() ->
    case os:type() of
        {win32, _} -> "heavy_workload.exe";
        _          -> "heavy_workload"
    end.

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

collect_port(Port) ->
    receive
        {Port, {data, _}}        -> collect_port(Port);
        {Port, {exit_status, 0}} -> ok;
        {Port, {exit_status, _}} -> {error, kernel_failed}
    end.

wait_async(0) -> ok;
wait_async(N) ->
    receive
        {done, _} -> wait_async(N - 1)
    end.
