-module(porto_allocation_http_handler).
-behavior(cowboy_handler).

-export([init/2]).

init(Req, Opts) ->
    Method = cowboy_req:method(Req),
    case Method of
        <<"POST">> ->
            {ok, Body, Req2} = cowboy_req:read_body(Req),
            handle_body(Body, Req2, Opts);
        _ ->
            Req2 = cowboy_req:reply(405,
                #{<<"content-type">> => <<"application/json">>},
                <<"{\"error\": \"Method Not Allowed\"}">>,
                Req),
            {ok, Req2, Opts}
    end.

handle_body(<<>>, Req, State) ->
    Req2 = cowboy_req:reply(400,
        #{<<"content-type">> => <<"application/json">>},
        <<"{\"error\": \"Empty request body\"}">>,
        Req),
    {ok, Req2, State};
handle_body(Body, Req, State) ->
    try jsx:decode(Body, [return_maps]) of
        #{<<"participant_id">> := PId,
          <<"allocation">>     := Alloc,
          <<"total_pool">>     := Pool,
          <<"min_share">>      := Min}
          when is_binary(PId), PId =/= <<>>,
               is_integer(Alloc), is_integer(Pool), is_integer(Min) ->
            {ok, Pid} = porto_allocation_sup:start_allocation(PId, Alloc, Pool, Min),
            try porto_allocation_actor:verify(Pid) of
                {ok, valid_proof} ->
                    try porto_allocation_actor:stop(Pid) catch _:_ -> ok end,
                    Req2 = cowboy_req:reply(200,
                        #{<<"content-type">> => <<"application/json">>},
                        <<"{\"status\": \"verified\", \"result\": \"valid_proof\"}">>,
                        Req),
                    {ok, Req2, State}
            catch
                exit:_ ->
                    Req2 = cowboy_req:reply(422,
                        #{<<"content-type">> => <<"application/json">>},
                        <<"{\"status\": \"rejected\", \"error\": \"constraint_violation\"}">>,
                        Req),
                    {ok, Req2, State}
            end;
        _ ->
            Req2 = cowboy_req:reply(400,
                #{<<"content-type">> => <<"application/json">>},
                <<"{\"error\": \"Missing or invalid allocation fields\"}">>,
                Req),
            {ok, Req2, State}
    catch _:_ ->
        Req2 = cowboy_req:reply(400,
            #{<<"content-type">> => <<"application/json">>},
            <<"{\"error\": \"Invalid JSON payload\"}">>,
            Req),
        {ok, Req2, State}
    end.
