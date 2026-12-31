#!/usr/bin/env escript
%% -*- erlang -*-
%% Multi-node distributed Erlang pg cluster verification script for PORTO.
%%
%% Usage:
%%   escript test_multinode_cluster.escript          (uses live leo CLI)
%%   escript test_multinode_cluster.escript --mock   (uses mock leo command)

main(Args) ->
    UseMock = lists:member("--mock", Args),
    LeoBin = case UseMock of
        true  -> mock_leo_cmd();
        false -> "leo"
    end,
    EbinPaths = resolve_ebin_paths(),
    case EbinPaths of
        [] ->
            io:format("ERROR: Compiled ebin directories not found. Run 'rebar3 compile' in core/ first.~n"),
            halt(1);
        _ ->
            ok
    end,

    Suffix = integer_to_list(erlang:unique_integer([positive])),
    TmpBase = case os:type() of
        {win32, _} -> os:getenv("TEMP", ".");
        _          -> "/tmp"
    end,
    MnesiaDir1 = filename:join(TmpBase, "porto_mn_n1_" ++ Suffix),
    MnesiaDir2 = filename:join(TmpBase, "porto_mn_n2_" ++ Suffix),
    Name1 = "porto_n1_" ++ Suffix,
    Name2 = "porto_n2_" ++ Suffix,
    Cookie = "porto_dev_cookie",

    io:format("=== PORTO Multi-Node Cluster Verification (mode=~s) ===~n",
              [case UseMock of true -> "mock"; false -> "live leo" end]),

    PaArgs = lists:flatmap(fun(P) -> ["-pa", filename:absname(P)] end, EbinPaths),
    {ok, Peer1, _} = peer:start_link(#{
        connection => standard_io,
        args => ["-sname", Name1, "-setcookie", Cookie | PaArgs]
    }),
    {ok, Peer2, _} = peer:start_link(#{
        connection => standard_io,
        args => ["-sname", Name2, "-setcookie", Cookie | PaArgs]
    }),

    try
        ok = bootstrap_peer(Peer1, MnesiaDir1, LeoBin),
        ok = bootstrap_peer(Peer2, MnesiaDir2, LeoBin),

        Node1 = peer:call(Peer1, erlang, node, [], 10000),
        Node2 = peer:call(Peer2, erlang, node, [], 10000),
        true = (Node1 =/= nonode@nohost),
        true = (Node2 =/= nonode@nohost),
        true = (Node1 =/= Node2),
        io:format("[1/6] Started distributed peers: ~p and ~p~n", [Node1, Node2]),

        pong = peer:call(Peer2, net_adm, ping, [Node1], 10000),
        Connected = peer:call(Peer2, erlang, nodes, [], 10000),
        true = lists:member(Node1, Connected),
        io:format("[2/6] Cluster connected: ~p sees nodes ~p~n", [Node2, Connected]),

        ResId = <<"cluster-res-1">>,
        {ok, Pid1} = peer:call(Peer1, porto_resource_sup, start_resource, [ResId], 10000),
        io:format("[3/6] Spawned supervised actor on ~p: ~p~n", [Node1, Pid1]),

        RemotePid = wait_remote_member(Peer2, porto_resources, Node1, [], 10000),
        true = (RemotePid =:= Pid1),
        Node1 = peer:call(Peer2, erlang, node, [RemotePid], 10000),
        io:format("[4/6] Discovered remote actor from ~p via pg: ~p (node=~p)~n",
                  [Node2, RemotePid, Node1]),

        Metrics = #{<<"id">> => 7},
        {ok, valid_proof} = peer:call(Peer2, porto_resource_actor, report_telemetry_sync,
                                      [RemotePid, Metrics], 30000),
        io:format("[5/6] Remote telemetry verification succeeded from ~p -> ~p~n",
                  [Node2, Node1]),

        true = peer:call(Peer2, erlang, exit, [RemotePid, simulated_cluster_crash], 10000),
        NewRemotePid = wait_remote_member(Peer2, porto_resources, Node1, [RemotePid], 10000),
        true = (NewRemotePid =/= RemotePid),
        Node1 = peer:call(Peer2, erlang, node, [NewRemotePid], 10000),
        {ok, Rehydrated} = peer:call(Peer2, porto_resource_actor, get_history,
                                     [NewRemotePid], 10000),
        true = (Rehydrated =:= [Metrics]),
        io:format("[6/6] Crash recovery propagated via pg: ~p -> ~p (history rehydrated)~n",
                  [RemotePid, NewRemotePid]),

        io:format("=== MULTI-NODE CLUSTER VERIFICATION PASSED ===~n")
    after
        stop_peer_safe(Peer2),
        stop_peer_safe(Peer1),
        remove_dir_recursive(MnesiaDir1),
        remove_dir_recursive(MnesiaDir2)
    end,
    halt(0).

resolve_ebin_paths() ->
    case filelib:wildcard("core/_build/default/lib/*/ebin") of
        [] -> filelib:wildcard("_build/default/lib/*/ebin");
        Paths -> Paths
    end.

bootstrap_peer(Peer, MnesiaDir, LeoBin) ->
    ok = peer:call(Peer, filelib, ensure_dir, [filename:join(MnesiaDir, "dummy")], 10000),
    ok = peer:call(Peer, application, set_env, [mnesia, dir, MnesiaDir], 10000),
    ok = peer:call(Peer, application, set_env, [core, http_port, 0], 10000),
    ok = peer:call(Peer, application, set_env, [core, leo_mode, local], 10000),
    ok = peer:call(Peer, application, set_env, [core, leo_bin, LeoBin], 10000),
    {ok, _} = peer:call(Peer, application, ensure_all_started, [core], 15000),
    ok.

wait_remote_member(Peer, Group, TargetNode, ExcludedPids, TimeoutMs) ->
    Deadline = erlang:monotonic_time(millisecond) + TimeoutMs,
    wait_remote_member_loop(Peer, Group, TargetNode, ExcludedPids, Deadline).

wait_remote_member_loop(Peer, Group, TargetNode, ExcludedPids, Deadline) ->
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
                    wait_remote_member_loop(Peer, Group, TargetNode, ExcludedPids, Deadline)
            end
    end.

mock_leo_cmd() ->
    case os:type() of
        {win32, _} -> "cmd /c exit 0 & rem";
        _          -> "true"
    end.

stop_peer_safe(Peer) ->
    try peer:stop(Peer) catch _:_ -> ok end.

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
