-module(porto_parity_tests).
-include_lib("eunit/include/eunit.hrl").

parity_suite_test_() ->
    {setup,
     fun setup/0,
     fun teardown/1,
     [
         {"Supervisor restarts crashed resource actor and preserves sibling",
          fun test_supervisor_restart_and_isolation/0},
         {"Root supervisor uses one_for_one and isolates bridge crash",
          fun test_root_supervisor_one_for_one/0},
         {"Bridge traps OS Port EXIT signals cleanly",
          fun test_bridge_exit_trapping/0},
         {"Equitable allocation actor valid and violation paths",
          fun test_equitable_allocation_actor/0},
         {"Sustainability quota actor data minimization and violation logging",
          fun test_sustainability_quota_actor/0},
         {"Service eligibility actor data minimization and violation logging",
          fun test_service_eligibility_actor/0},
         {"Certificate aggregation pseudonymizes IDs and detects tampering",
          fun test_certificate_aggregation/0},
         {"Fault-recovery benchmark returns valid timing stats",
          fun test_fault_recovery_benchmark/0},
         {"Each resource actor owns an isolated lifecycle-bound bridge",
          fun test_dedicated_bridge_per_actor/0},
         {"HTTP endpoints handle /track and /allocate with status codes",
          fun test_http_endpoints/0},
         {"Multi-node distributed pg cluster discovers remote actors and survives restarts",
          {timeout, 30, fun test_multinode_pg_cluster/0}}
     ]}.

setup() ->
    Unique = integer_to_list(erlang:unique_integer([positive])),
    TmpBase = case os:type() of
        {win32, _} -> os:getenv("TEMP", ".");
        _          -> "/tmp"
    end,
    MnesiaDir = filename:join(TmpBase, "porto_parity_mnesia_" ++ Unique),
    ok = filelib:ensure_dir(filename:join(MnesiaDir, "dummy")),
    try mnesia:stop() catch _:_ -> ok end,
    ok = application:set_env(mnesia, dir, MnesiaDir),
    ok = application:set_env(core, leo_mode, local),
    ok = application:set_env(core, leo_bin, mock_leo_cmd(ok)),
    case mnesia:create_schema([node()]) of
        ok -> ok;
        {error, {_, {already_exists, _}}} -> ok
    end,
    ok = mnesia:start(),
    case mnesia:create_table(porto_state,
            [{attributes, [id, history]},
             {disc_copies, [node()]}]) of
        {atomic, ok} -> ok;
        {aborted, {already_exists, _}} -> ok
    end,
    ok = mnesia:wait_for_tables([porto_state], 5000),
    {ok, SupPid} = porto_core_sup:start_link(),
    #{sup_pid => SupPid, mnesia_dir => MnesiaDir}.

teardown(#{sup_pid := SupPid, mnesia_dir := MnesiaDir}) ->
    unlink(SupPid),
    exit(SupPid, shutdown),
    timer:sleep(50),
    try mnesia:stop() catch _:_ -> ok end,
    remove_dir_recursive(MnesiaDir),
    ok.

test_supervisor_restart_and_isolation() ->
    ResA = <<"res-restart-a">>,
    ResB = <<"res-sibling-b">>,
    HistoryEntry = #{<<"id">> => 7, <<"metric">> => 42},
    ok = mnesia:activity(transaction, fun() ->
        mnesia:write({porto_state, ResA, [HistoryEntry]})
    end),
    {ok, PidA} = porto_resource_sup:start_resource(ResA),
    {ok, PidB} = porto_resource_sup:start_resource(ResB),
    ?assertEqual({ok, [HistoryEntry]}, porto_resource_actor:get_history(PidA)),

    Existing = sets:from_list(pg:get_members(porto_cluster, porto_resources)),
    MRef = erlang:monitor(process, PidA),
    T0 = erlang:monotonic_time(microsecond),
    exit(PidA, simulated_panic),
    receive
        {'DOWN', MRef, process, PidA, _} -> ok
    after 2000 ->
        ?assert(false)
    end,
    NewPidA = wait_new_member(porto_resources, Existing, 2000),
    {ok, Rehydrated} = porto_resource_actor:get_history(NewPidA),
    ElapsedUs = erlang:monotonic_time(microsecond) - T0,

    ?assertNotEqual(PidA, NewPidA),
    ?assert(is_process_alive(NewPidA)),
    ?assert(is_process_alive(PidB)),
    ?assertEqual([HistoryEntry], Rehydrated),
    ?assert(ElapsedUs < 500000),

    ok = porto_resource_actor:stop(NewPidA),
    ok = porto_resource_actor:stop(PidB).

test_root_supervisor_one_for_one() ->
    SupPid = whereis(porto_core_sup),
    ResSupPid = whereis(porto_resource_sup),
    BridgePid = whereis(porto_leo_bridge),
    ?assert(is_pid(SupPid)),
    ?assert(is_pid(ResSupPid)),
    ?assert(is_pid(BridgePid)),

    MRef = erlang:monitor(process, BridgePid),
    exit(BridgePid, kill),
    receive
        {'DOWN', MRef, process, BridgePid, _} -> ok
    after 2000 ->
        ?assert(false)
    end,
    NewBridgePid = wait_registered(porto_leo_bridge, BridgePid, 2000),
    ?assertNotEqual(BridgePid, NewBridgePid),
    ?assertEqual(SupPid, whereis(porto_core_sup)),
    ?assertEqual(ResSupPid, whereis(porto_resource_sup)).

test_bridge_exit_trapping() ->
    Ref = make_ref(),
    From = {self(), Ref},
    State = #{pending_verifications => #{mock_port => From}, port_outputs => #{mock_port => <<"panic">>}},
    {noreply, NewState} = porto_leo_bridge:handle_info({'EXIT', mock_port, killed}, State),
    ?assertEqual(#{}, maps:get(pending_verifications, NewState)),
    ?assertEqual(#{}, maps:get(port_outputs, NewState)),
    receive
        {Ref, Reply} -> ?assertEqual({error, invalid_proof}, Reply)
    after 1000 ->
        ?assert(false)
    end.

test_equitable_allocation_actor() ->
    ok = application:set_env(core, leo_bin, mock_leo_cmd(ok)),
    PIdOk = <<"inst-alloc-ok">>,
    SecretAlloc = 777,
    {ok, PidOk} = porto_allocation_sup:start_allocation(PIdOk, SecretAlloc, 1000, 100),
    ?assertEqual({ok, valid_proof}, porto_allocation_actor:verify(PidOk)),
    ?assertEqual([{porto_state, PIdOk, {verified, 1000, 100, valid_proof}}],
                 read_mnesia(PIdOk)),
    ok = porto_allocation_actor:stop(PidOk),

    ok = application:set_env(core, leo_bin, mock_leo_cmd(fail)),
    PIdFail = <<"inst-alloc-fail">>,
    {ok, PidFail} = porto_allocation_sup:start_allocation(PIdFail, 50, 1000, 100),
    Existing = sets:from_list(pg:get_members(porto_cluster, porto_allocations)),
    ?assertExit({{{allocation_violation, PIdFail, invalid_proof}, _}, _},
                porto_allocation_actor:verify(PidFail)),
    NewPidFail = wait_new_member(porto_allocations, Existing, 2000),
    ?assertNotEqual(PidFail, NewPidFail),
    ?assert(is_process_alive(NewPidFail)),
    ok = porto_allocation_actor:stop(NewPidFail),
    ok = application:set_env(core, leo_bin, mock_leo_cmd(ok)).

test_sustainability_quota_actor() ->
    ok = application:set_env(core, leo_bin, mock_leo_cmd(ok)),
    PIdOk = <<"org-quota-ok">>,
    SecretUsageOk = 45,
    {ok, PidOk} = porto_quota_sup:start_quota_check(PIdOk, SecretUsageOk, 100),
    ?assertEqual({ok, valid_proof}, porto_quota_actor:verify(PidOk)),
    ?assertEqual([{porto_state, PIdOk, {quota_compliant, 100, valid_proof}}],
                 read_mnesia(PIdOk)),
    ok = porto_quota_actor:stop(PidOk),

    ok = application:set_env(core, leo_bin, mock_leo_cmd(fail)),
    PIdFail = <<"org-quota-fail">>,
    SecretUsageFail = 150,
    {ok, PidFail} = porto_quota_sup:start_quota_check(PIdFail, SecretUsageFail, 100),
    Existing = sets:from_list(pg:get_members(porto_cluster, porto_quota_checks)),
    ?assertExit({{{quota_violation, PIdFail, invalid_proof}, _}, _},
                porto_quota_actor:verify(PidFail)),
    ?assertEqual([{porto_state, PIdFail, {quota_non_compliant, 100, invalid_proof}}],
                 read_mnesia(PIdFail)),
    NewPidFail = wait_new_member(porto_quota_checks, Existing, 2000),
    ?assertNotEqual(PidFail, NewPidFail),
    ok = porto_quota_actor:stop(NewPidFail),
    ok = application:set_env(core, leo_bin, mock_leo_cmd(ok)).

test_service_eligibility_actor() ->
    ok = application:set_env(core, leo_bin, mock_leo_cmd(ok)),
    AIdOk = <<"applicant-ok">>,
    SecretScoreOk = 25,
    {ok, PidOk} = porto_eligibility_sup:start_eligibility_check(AIdOk, SecretScoreOk, 50),
    ?assertEqual({ok, valid_proof}, porto_eligibility_actor:verify(PidOk)),
    ?assertEqual([{porto_state, AIdOk, {eligible, 50}}],
                 read_mnesia(AIdOk)),
    ok = porto_eligibility_actor:stop(PidOk),

    ok = application:set_env(core, leo_bin, mock_leo_cmd(fail)),
    AIdFail = <<"applicant-fail">>,
    SecretScoreFail = 80,
    {ok, PidFail} = porto_eligibility_sup:start_eligibility_check(AIdFail, SecretScoreFail, 50),
    Existing = sets:from_list(pg:get_members(porto_cluster, porto_eligibility_checks)),
    ?assertExit({{{eligibility_violation, AIdFail, invalid_proof}, _}, _},
                porto_eligibility_actor:verify(PidFail)),
    ?assertEqual([{porto_state, AIdFail, {ineligible, 50}}],
                 read_mnesia(AIdFail)),
    NewPidFail = wait_new_member(porto_eligibility_checks, Existing, 2000),
    ?assertNotEqual(PidFail, NewPidFail),
    ok = porto_eligibility_actor:stop(NewPidFail),
    ok = application:set_env(core, leo_bin, mock_leo_cmd(ok)).

test_certificate_aggregation() ->
    Entries = [
        {<<"secret-participant-1">>, {verified, 100, 10, valid_proof}},
        {<<"secret-participant-2">>, {eligible, 50}}
    ],
    {ok, Cert} = porto_certificate:aggregate(Entries),
    ?assertEqual(2, maps:get(count, Cert)),
    ?assertEqual(ok, porto_certificate:verify_certificate(Cert)),
    Commitments = maps:get(commitments, Cert),
    lists:foreach(fun(C) ->
        ?assert(is_integer(maps:get(entity_hash, C))),
        ?assertNot(maps:is_key(entity_id, C))
    end, Commitments),
    Tampered = Cert#{root_hash => <<"0000000000000000000000000000000000000000000000000000000000000000">>},
    ?assertEqual({error, invalid_certificate}, porto_certificate:verify_certificate(Tampered)).

test_fault_recovery_benchmark() ->
    Stats = porto_benchmark:run_fault_recovery(5),
    ?assertEqual(5, maps:get(trials, Stats)),
    ?assert(maps:get(mean_ms, Stats) >= 0.0),
    ?assert(maps:get(min_ms, Stats) =< maps:get(max_ms, Stats)).

test_dedicated_bridge_per_actor() ->
    SharedBridge = whereis(porto_leo_bridge),
    {ok, Actor1} = porto_resource_sup:start_resource(<<"res-bridge-1">>),
    {ok, Actor2} = porto_resource_sup:start_resource(<<"res-bridge-2">>),
    {ok, Bridge1} = porto_resource_actor:get_bridge(Actor1),
    {ok, Bridge2} = porto_resource_actor:get_bridge(Actor2),
    ?assert(is_pid(Bridge1)),
    ?assert(is_pid(Bridge2)),
    ?assertNotEqual(Bridge1, Bridge2),
    ?assertNotEqual(Bridge1, SharedBridge),
    ?assertNotEqual(Bridge2, SharedBridge),
    ?assert(is_process_alive(Bridge1)),
    ?assert(is_process_alive(Bridge2)),

    Existing = sets:from_list(pg:get_members(porto_cluster, porto_resources)),
    MRefB1 = erlang:monitor(process, Bridge1),
    exit(Actor1, simulated_panic),
    receive
        {'DOWN', MRefB1, process, Bridge1, _} -> ok
    after 2000 ->
        ?assert(false)
    end,
    Actor1New = wait_new_member(porto_resources, Existing, 2000),
    {ok, Bridge1New} = porto_resource_actor:get_bridge(Actor1New),
    ?assertNotEqual(Actor1, Actor1New),
    ?assertNotEqual(Bridge1, Bridge1New),
    ?assert(is_process_alive(Bridge1New)),
    ?assert(is_process_alive(Actor2)),
    ?assertEqual({ok, Bridge2}, porto_resource_actor:get_bridge(Actor2)),

    MRefB1New = erlang:monitor(process, Bridge1New),
    MRefB2 = erlang:monitor(process, Bridge2),
    ok = porto_resource_actor:stop(Actor1New),
    ok = porto_resource_actor:stop(Actor2),
    receive {'DOWN', MRefB1New, process, Bridge1New, _} -> ok after 2000 -> ?assert(false) end,
    receive {'DOWN', MRefB2, process, Bridge2, _} -> ok after 2000 -> ?assert(false) end.

test_http_endpoints() ->
    {ok, _} = application:ensure_all_started(cowboy),
    {ok, _} = application:ensure_all_started(inets),
    Port = 18088,
    Dispatch = cowboy_router:compile([
        {'_', [
            {"/track", porto_http_handler, [{action, track}]},
            {"/allocate", porto_allocation_http_handler, []}
        ]}
    ]),
    {ok, _} = cowboy:start_clear(porto_test_http_listener,
        [{port, Port}],
        #{env => #{dispatch => Dispatch}}),
    Base = "http://127.0.0.1:" ++ integer_to_list(Port),
    try
        ok = application:set_env(core, leo_bin, mock_leo_cmd(ok)),
        {ok, {{_, 405, _}, _, _}} = httpc:request(get, {Base ++ "/track", []}, [], []),
        {ok, {{_, 400, _}, _, _}} = httpc:request(post, {Base ++ "/track", [], "application/json", ""}, [], []),
        {ok, {{_, 200, _}, _, _}} = httpc:request(post, {Base ++ "/track", [], "application/json",
            "{\"resource_id\":\"http-node-1\"}"}, [], []),
        {ok, {{_, 200, _}, _, _}} = httpc:request(post, {Base ++ "/track", [], "application/json",
            "{\"resource_id\":\"http-node-2\",\"data\":{\"id\":2}}"}, [], []),
        {ok, {{_, 400, _}, _, _}} = httpc:request(post, {Base ++ "/allocate", [], "application/json", "{}"}, [], []),
        {ok, {{_, 200, _}, _, BodyOk}} = httpc:request(post, {Base ++ "/allocate", [], "application/json",
            "{\"participant_id\":\"http-inst-ok\",\"allocation\":50,\"total_pool\":100,\"min_share\":10}"}, [], []),
        ?assert(string:find(BodyOk, "verified") =/= nomatch),

        ok = application:set_env(core, leo_bin, mock_leo_cmd(fail)),
        {ok, {{_, 422, _}, _, BodyFail}} = httpc:request(post, {Base ++ "/allocate", [], "application/json",
            "{\"participant_id\":\"http-inst-fail\",\"allocation\":5,\"total_pool\":100,\"min_share\":10}"}, [], []),
        ?assert(string:find(BodyFail, "constraint_violation") =/= nomatch)
    after
        ok = application:set_env(core, leo_bin, mock_leo_cmd(ok)),
        try cowboy:stop_listener(porto_test_http_listener) catch _:_ -> ok end
    end.

test_multinode_pg_cluster() ->
    CoreEbin = filename:dirname(code:which(porto_core_sup)),
    PaArgs = lists:flatmap(fun(P) -> ["-pa", filename:absname(P)] end,
                           discover_peer_ebins(CoreEbin)),

    Suffix = integer_to_list(erlang:unique_integer([positive])),
    TmpBase = case os:type() of
        {win32, _} -> os:getenv("TEMP", ".");
        _          -> "/tmp"
    end,
    MnesiaDir1 = filename:join(TmpBase, "porto_eunit_mn1_" ++ Suffix),
    MnesiaDir2 = filename:join(TmpBase, "porto_eunit_mn2_" ++ Suffix),
    Cookie = "porto_dev_cookie",
    MockCmd = mock_leo_cmd(ok),

    {ok, Peer1, _} = peer:start_link(#{
        connection => standard_io,
        args => ["-sname", "porto_e1_" ++ Suffix, "-setcookie", Cookie | PaArgs]
    }),
    {ok, Peer2, _} = peer:start_link(#{
        connection => standard_io,
        args => ["-sname", "porto_e2_" ++ Suffix, "-setcookie", Cookie | PaArgs]
    }),
    try
        ok = bootstrap_cluster_peer(Peer1, MnesiaDir1, MockCmd),
        ok = bootstrap_cluster_peer(Peer2, MnesiaDir2, MockCmd),

        Node1 = peer:call(Peer1, erlang, node, [], 10000),
        Node2 = peer:call(Peer2, erlang, node, [], 10000),
        ?assertNotEqual(nonode@nohost, Node1),
        ?assertNotEqual(nonode@nohost, Node2),
        ?assertNotEqual(Node1, Node2),

        ?assertEqual(pong, peer:call(Peer2, net_adm, ping, [Node1], 10000)),

        ResId = <<"cluster-eunit-res-1">>,
        {ok, Pid1} = peer:call(Peer1, porto_resource_sup, start_resource, [ResId], 10000),
        RemotePid = wait_remote_pg_member(Peer2, porto_resources, Node1, [], 10000),
        ?assertEqual(Pid1, RemotePid),
        ?assertEqual(Node1, peer:call(Peer2, erlang, node, [RemotePid], 10000)),

        Metrics = #{<<"id">> => 7},
        ?assertEqual({ok, valid_proof},
                     peer:call(Peer2, porto_resource_actor, report_telemetry_sync,
                               [RemotePid, Metrics], 15000)),

        true = peer:call(Peer2, erlang, exit, [RemotePid, simulated_cluster_crash], 10000),
        NewRemotePid = wait_remote_pg_member(Peer2, porto_resources, Node1, [RemotePid], 10000),
        ?assertNotEqual(RemotePid, NewRemotePid),
        ?assertEqual(Node1, peer:call(Peer2, erlang, node, [NewRemotePid], 10000)),
        ?assertEqual({ok, [Metrics]},
                     peer:call(Peer2, porto_resource_actor, get_history, [NewRemotePid], 10000))
    after
        try peer:stop(Peer2) catch _:_ -> ok end,
        try peer:stop(Peer1) catch _:_ -> ok end,
        remove_dir_recursive(MnesiaDir1),
        remove_dir_recursive(MnesiaDir2)
    end.

discover_peer_ebins(CoreEbin) ->
    LibDir = filename:dirname(filename:dirname(CoreEbin)),
    case filelib:wildcard(filename:join([LibDir, "*", "ebin"])) of
        [] -> [CoreEbin];
        Paths -> Paths
    end.

bootstrap_cluster_peer(Peer, MnesiaDir, LeoBin) ->
    ok = peer:call(Peer, filelib, ensure_dir, [filename:join(MnesiaDir, "dummy")], 10000),
    ok = peer:call(Peer, application, set_env, [mnesia, dir, MnesiaDir], 10000),
    ok = peer:call(Peer, application, set_env, [core, http_port, 0], 10000),
    ok = peer:call(Peer, application, set_env, [core, leo_mode, local], 10000),
    ok = peer:call(Peer, application, set_env, [core, leo_bin, LeoBin], 10000),
    {ok, _} = peer:call(Peer, application, ensure_all_started, [core], 15000),
    ok.

wait_remote_pg_member(Peer, Group, TargetNode, ExcludedPids, TimeoutMs) ->
    Deadline = erlang:monotonic_time(millisecond) + TimeoutMs,
    wait_remote_pg_member_loop(Peer, Group, TargetNode, ExcludedPids, Deadline).

wait_remote_pg_member_loop(Peer, Group, TargetNode, ExcludedPids, Deadline) ->
    Members = peer:call(Peer, pg, get_members, [porto_cluster, Group], 5000),
    Matches = [P || P <- Members,
                    peer:call(Peer, erlang, node, [P], 5000) =:= TargetNode,
                    not lists:member(P, ExcludedPids)],
    case Matches of
        [Pid | _] ->
            Pid;
        [] ->
            case erlang:monotonic_time(millisecond) >= Deadline of
                true  -> error({remote_member_timeout, Group, TargetNode});
                false ->
                    timer:sleep(25),
                    wait_remote_pg_member_loop(Peer, Group, TargetNode, ExcludedPids, Deadline)
            end
    end.

mock_leo_cmd(ok) ->
    case os:type() of
        {win32, _} -> "cmd /c exit 0 & rem";
        _          -> "true"
    end;
mock_leo_cmd(fail) ->
    case os:type() of
        {win32, _} -> "cmd /c exit 1 & rem";
        _          -> "false"
    end.

read_mnesia(Key) ->
    mnesia:activity(transaction, fun() -> mnesia:read({porto_state, Key}) end).

wait_new_member(Group, Existing, TimeoutMs) ->
    Deadline = erlang:monotonic_time(millisecond) + TimeoutMs,
    wait_new_member_loop(Group, Existing, Deadline).

wait_new_member_loop(Group, Existing, Deadline) ->
    Members = pg:get_members(porto_cluster, Group),
    case [P || P <- Members, not sets:is_element(P, Existing)] of
        [NewPid | _] -> NewPid;
        [] ->
            case erlang:monotonic_time(millisecond) >= Deadline of
                true  -> error({restart_timeout, Group});
                false ->
                    timer:sleep(1),
                    wait_new_member_loop(Group, Existing, Deadline)
            end
    end.

wait_registered(Name, OldPid, TimeoutMs) ->
    Deadline = erlang:monotonic_time(millisecond) + TimeoutMs,
    wait_registered_loop(Name, OldPid, Deadline).

wait_registered_loop(Name, OldPid, Deadline) ->
    case whereis(Name) of
        Pid when is_pid(Pid), Pid =/= OldPid -> Pid;
        _ ->
            case erlang:monotonic_time(millisecond) >= Deadline of
                true  -> error({register_timeout, Name});
                false ->
                    timer:sleep(1),
                    wait_registered_loop(Name, OldPid, Deadline)
            end
    end.

remove_dir_recursive(Dir) ->
    case file:list_dir(Dir) of
        {ok, Files} ->
            lists:foreach(fun(F) ->
                Path = filename:join(Dir, F),
                case filelib:is_dir(Path) of
                    true  -> remove_dir_recursive(Path);
                    false -> file:delete(Path)
                end
            end, Files),
            file:del_dir(Dir);
        {error, _} ->
            ok
    end.
