-module(porto_resource_actor).
-behaviour(gen_server).

-export([start_link/1, stop/1, report_telemetry/2, report_telemetry_sync/2,
         run_workload_sync/1, get_history/1, get_bridge/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2, code_change/3]).

start_link(ResourceId) ->
    gen_server:start_link(?MODULE, [ResourceId], []).

stop(Pid) ->
    gen_server:stop(Pid).

report_telemetry(Pid, Metrics) ->
    gen_server:cast(Pid, {report, Metrics}).

report_telemetry_sync(Pid, Metrics) ->
    gen_server:call(Pid, {report_sync, Metrics}, infinity).

run_workload_sync(Pid) ->
    gen_server:call(Pid, run_workload_sync, infinity).

get_history(Pid) ->
    gen_server:call(Pid, get_history, infinity).

get_bridge(Pid) ->
    gen_server:call(Pid, get_bridge, infinity).

init([ResourceId]) ->
    pg:join(porto_cluster, porto_resources, self()),
    {ok, BridgePid} = porto_leo_bridge:start_link_isolated(),

    %% Mnesia Crash Recovery Rehydration Implementation
    RecoveredHistory = mnesia:activity(transaction, fun() ->
        case mnesia:read({porto_state, ResourceId}) of
            [{porto_state, ResourceId, SavedHistory}] when is_list(SavedHistory) -> SavedHistory;
            _ -> []
        end
    end),

    io:format("Starting Resource Actor [~p] and joining global cluster group. State length: ~p~n",
              [ResourceId, length(RecoveredHistory)]),
    {ok, #{id => ResourceId, bridge_pid => BridgePid, state_history => RecoveredHistory}}.

handle_cast({report, Metrics}, State = #{id := RId, bridge_pid := BridgePid, state_history := History}) ->
    io:format("Actor ~p received telemetry: ~p~n", [RId, Metrics]),
    %% Verify proof before persisting state so invalid telemetry never commits to Mnesia
    {ok, ProofResult} = porto_leo_bridge:verify_proof(BridgePid, Metrics),
    io:format("Zero-Knowledge Verification result for ~p: ~p~n", [RId, ProofResult]),
    NewHistory = [Metrics | History],
    mnesia:activity(transaction, fun() ->
        mnesia:write({porto_state, RId, NewHistory})
    end),
    {noreply, State#{state_history => NewHistory}};

handle_cast(_Msg, State) ->
    {noreply, State}.

handle_call({report_sync, Metrics}, _From, State = #{id := RId, bridge_pid := BridgePid, state_history := History}) ->
    %% Verify proof before persisting state so invalid telemetry never commits to Mnesia
    {ok, ProofResult} = porto_leo_bridge:verify_proof(BridgePid, Metrics),
    NewHistory = [Metrics | History],
    mnesia:activity(transaction, fun() ->
        mnesia:write({porto_state, RId, NewHistory})
    end),
    {reply, {ok, ProofResult}, State#{state_history => NewHistory}};

handle_call(run_workload_sync, _From, State = #{id := RId, bridge_pid := BridgePid, state_history := History}) ->
    {ok, ProofResult} = porto_leo_bridge:verify_workload(BridgePid),
    Entry = {workload_verified, erlang:system_time(microsecond)},
    NewHistory = [Entry | History],
    mnesia:activity(transaction, fun() ->
        mnesia:write({porto_state, RId, NewHistory})
    end),
    {reply, {ok, ProofResult}, State#{state_history => NewHistory}};

handle_call(get_history, _From, State = #{state_history := History}) ->
    {reply, {ok, History}, State};

handle_call(get_bridge, _From, State = #{bridge_pid := BridgePid}) ->
    {reply, {ok, BridgePid}, State};

handle_call(_Request, _From, State) ->
    {reply, ok, State}.

handle_info(_Info, State) ->
    {noreply, State}.

terminate(_Reason, _State) ->
    ok.

code_change(_OldVsn, State, _Extra) ->
    {ok, State}.
