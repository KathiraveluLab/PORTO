-module(porto_certificate).

-export([aggregate/1, aggregate_from_mnesia/0, verify_certificate/1, pseudonymize/1]).

%% @doc Pseudonymizes an entity identifier via SHA-256 truncated to 128 bits.
pseudonymize(EntityId) ->
    <<Hash:128, _/binary>> = crypto:hash(sha256, term_to_binary(EntityId)),
    Hash.

%% @doc Aggregates a list of {EntityId, Outcome} micro-state entries into a
%% verifiable allocation certificate without exposing raw participant identities.
aggregate(Entries) when is_list(Entries) ->
    Commitments0 = [#{entity_hash => pseudonymize(EntityId),
                      commitment => sha256_hex(term_to_binary({pseudonymize(EntityId), Outcome})),
                      outcome => Outcome}
                    || {EntityId, Outcome} <- Entries],
    Commitments = lists:sort(
        fun(#{entity_hash := H1, commitment := C1}, #{entity_hash := H2, commitment := C2}) ->
            {H1, C1} =< {H2, C2}
        end,
        Commitments0),
    RootHash = sha256_hex(term_to_binary(Commitments)),
    Certificate = #{
        epoch_timestamp => erlang:system_time(second),
        count           => length(Commitments),
        commitments     => Commitments,
        root_hash       => RootHash
    },
    {ok, Certificate}.

%% @doc Reads all committed micro-state records from Mnesia and aggregates a certificate.
aggregate_from_mnesia() ->
    Entries = mnesia:activity(transaction, fun() ->
        Keys = mnesia:all_keys(porto_state),
        lists:flatmap(fun(Key) ->
            case mnesia:read({porto_state, Key}) of
                [{porto_state, Key, Outcome}] -> [{Key, Outcome}];
                [] -> []
            end
        end, Keys)
    end),
    aggregate(Entries).

%% @doc Verifies the integrity of a previously generated allocation certificate.
verify_certificate(#{commitments := Commitments, root_hash := RootHash})
  when is_list(Commitments), is_binary(RootHash) ->
    Expected = sha256_hex(term_to_binary(Commitments)),
    case Expected =:= RootHash of
        true  -> ok;
        false -> {error, invalid_certificate}
    end;
verify_certificate(_) ->
    {error, invalid_certificate}.

sha256_hex(Bin) ->
    Digest = crypto:hash(sha256, Bin),
    list_to_binary(lists:flatten([io_lib:format("~2.16.0b", [Byte]) || <<Byte>> <= Digest])).
