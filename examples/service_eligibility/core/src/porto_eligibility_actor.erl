-module(porto_eligibility_actor).
-behaviour(gen_server).

-export([start_link/3, stop/1, verify/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2, code_change/3]).

start_link(ApplicantId, Score, Threshold) ->
    gen_server:start_link(?MODULE, [ApplicantId, Score, Threshold], []).

stop(Pid) ->
    gen_server:stop(Pid).

verify(Pid) ->
    gen_server:call(Pid, verify, infinity).

init([ApplicantId, Score, Threshold]) ->
    pg:join(porto_cluster, porto_eligibility_checks, self()),
    io:format("Eligibility Actor started for applicant ~p~n", [ApplicantId]),
    {ok, #{applicant_id => ApplicantId,
           score        => Score,
           threshold    => Threshold}}.

handle_call(verify, _From, State = #{applicant_id := AId,
                                     score        := Score,
                                     threshold    := Threshold}) ->
    %% Data minimization: applicant score is never persisted to Mnesia.
    %% On violation, record ineligibility event and enforce hard-error policy.
    case porto_leo_bridge:verify_eligibility(AId, Score, Threshold) of
        {ok, Result} ->
            io:format("Eligibility verified for ~p: ~p~n", [AId, Result]),
            mnesia:activity(transaction, fun() ->
                mnesia:write({porto_state, AId, {eligible, Threshold}})
            end),
            {reply, {ok, Result}, State};
        {error, Reason} ->
            mnesia:activity(transaction, fun() ->
                mnesia:write({porto_state, AId, {ineligible, Threshold}})
            end),
            error({eligibility_violation, AId, Reason})
    end;

handle_call(_Request, _From, State) ->
    {reply, ok, State}.

handle_cast(_Msg, State) -> {noreply, State}.
handle_info(_Info, State) -> {noreply, State}.
terminate(_Reason, _State) -> ok.
code_change(_OldVsn, State, _Extra) -> {ok, State}.
