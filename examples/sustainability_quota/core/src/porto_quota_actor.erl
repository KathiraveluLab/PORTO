-module(porto_quota_actor).
-behaviour(gen_server).

-export([start_link/3, stop/1, verify/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2, code_change/3]).

start_link(ParticipantId, Usage, Quota) ->
    gen_server:start_link(?MODULE, [ParticipantId, Usage, Quota], []).

stop(Pid) ->
    gen_server:stop(Pid).

verify(Pid) ->
    gen_server:call(Pid, verify, infinity).

init([ParticipantId, Usage, Quota]) ->
    pg:join(porto_cluster, porto_quota_checks, self()),
    io:format("Quota Actor started for participant ~p~n", [ParticipantId]),
    {ok, #{participant_id => ParticipantId,
           usage          => Usage,
           quota          => Quota}}.

handle_call(verify, _From, State = #{participant_id := PId,
                                     usage          := Usage,
                                     quota          := Quota}) ->
    %% Hard-error policy: record compliance outcome without exposing private usage,
    %% and crash on violation so supervisor restarts cleanly.
    case porto_leo_bridge:verify_quota(PId, Usage, Quota) of
        {ok, Result} ->
            io:format("Quota verified for ~p: ~p~n", [PId, Result]),
            mnesia:activity(transaction, fun() ->
                mnesia:write({porto_state, PId, {quota_compliant, Quota, Result}})
            end),
            {reply, {ok, Result}, State};
        {error, Reason} ->
            mnesia:activity(transaction, fun() ->
                mnesia:write({porto_state, PId, {quota_non_compliant, Quota, Reason}})
            end),
            error({quota_violation, PId, Reason})
    end;

handle_call(_Request, _From, State) ->
    {reply, ok, State}.

handle_cast(_Msg, State) -> {noreply, State}.
handle_info(_Info, State) -> {noreply, State}.
terminate(_Reason, _State) -> ok.
code_change(_OldVsn, State, _Extra) -> {ok, State}.
