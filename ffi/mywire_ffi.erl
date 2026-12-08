%% SPDX-License-Identifier: Apache-2.0

-module(mywire_ffi).
-export([connect/5, connect_verified/6, open_for_pool/6, pool_alive/1, pool_close/1, migration_connection/7, close/1, query/3, transaction/2, savepoint/2]).

connect(Host, Port, User, Password, Database) ->
    start(connection_options(Host, Port, User, Password, Database)).

connect_verified(Host, Port, User, Password, Database, CaFile) ->
    case tls_options(Host, CaFile) of
        {ok, Tls} -> start(Tls ++ connection_options(Host, Port, User, Password, Database));
        Error -> Error
    end.

%% Keep the connection linked to the Pooka pool owner, so a pool crash
%% also shuts down its MySQL processes.
open_for_pool(Host, Port, User, Password, Database, CaFile) ->
    case pool_options(Host, CaFile) of
        {ok, Tls} ->
            case start_linked(Tls ++ connection_options(Host, Port, User, Password, Database)) of
                {ok, Connection} -> {ok, Connection};
                _ -> {error, <<"Could not connect to MySQL">>}
            end;
        Error -> Error
    end.

pool_alive(Connection) -> is_process_alive(Connection).

pool_close(Connection) ->
    unlink(Connection),
    close(Connection).

pool_options(_, none) -> {ok, []};
pool_options(Host, {some, CaFile}) -> tls_options(Host, CaFile).

tls_options(Host, CaFile) ->
    Name = binary_to_list(Host),
    case Name =:= [] orelse element(1, inet:parse_address(Name)) =:= ok of
        true -> {error, <<"Verified MySQL TLS requires a DNS hostname">>};
        false ->
            case CaFile =/= <<>> andalso filelib:is_regular(CaFile) of
                false -> {error, <<"The MySQL TLS CA file is missing">>};
                true ->
                    case application:ensure_all_started(ssl) of
                        {ok, _} ->
                            % Explicit SNI also sets the peer hostname to verify.
                            {ok, [{ssl, [{verify, verify_peer},
                                         {server_name_indication, Name},
                                         {cacertfile, binary_to_list(CaFile)},
                                         {versions, ['tlsv1.3', 'tlsv1.2']}]}]};
                        {error, _} -> {error, <<"Could not start MySQL TLS">>}
                    end
            end
    end.

%% A dedicated connection holds the advisory lock through implicit DDL
%% commits. Closing the linked connection also releases the lock if the
%% migration owner exits before the callback completes.
migration_connection(Host, Port, User, Password, Database, CaFile, Work) ->
    case pool_options(Host, CaFile) of
        {ok, Tls} ->
            Options = Tls ++ connection_options(Host, Port, User, Password, Database),
            case start_linked(Options) of
                {ok, Connection} ->
                    try
                        Query = <<"SELECT GET_LOCK(CONCAT('mywire:', SHA2(DATABASE(), 224)), 5)">>,
                        case mysql:query(Connection, Query) of
                            {ok, _, [[1]]} -> Work(Connection);
                            _ -> {error, <<"Could not acquire the MySQL migration lock">>}
                        end
                    after close(Connection)
                    end;
                _ -> {error, <<"Could not connect to MySQL">>}
            end;
        Error -> Error
    end.

connection_options(Host, Port, User, Password, Database) ->
    [{host, binary_to_list(Host)}, {port, Port}, {user, User},
     {password, Password}, {database, Database}, {connect_timeout, 5000}].

start(Options) ->
    case start_linked(Options) of
        {ok, Connection} ->
            unlink(Connection),
            {ok, Connection};
        _ -> {error, <<"Could not connect to MySQL">>}
    end.

%% A connection that fails to start sends an exit signal down its link.
%% Trap it while starting, so a refused connection is an error value and
%% not a crash of the caller.
start_linked(Options) ->
    Trapping = process_flag(trap_exit, true),
    Result = try mysql:start_link(Options)
             catch _:Reason -> {error, Reason}
             end,
    case Result of
        {ok, _} -> ok;
        _ -> receive {'EXIT', _, _} -> ok after 100 -> ok end
    end,
    process_flag(trap_exit, Trapping),
    Result.

close(Connection) ->
    try mysql:stop(Connection), nil
    catch _:_ -> nil
    end.

query(Connection, Sql, Parameters) ->
    try
        Values = [parameter(Parameter) || Parameter <- Parameters],
        case mysql:query(Connection, Sql, Values) of
            {ok, Columns, Rows} when is_list(Columns) -> {ok, {rows(Rows), length(Rows), none}};
            ok ->
                Id = mysql:insert_id(Connection),
                {ok, {[], mysql:affected_rows(Connection),
                      case Id of 0 -> none; _ -> {some, Id} end}};
            {error, Reason} -> {error, query_failure(Reason)};
            _ -> {error, <<"The MySQL statement failed">>}
        end
    catch error:unsupported_column_type -> {error, <<"row decoding failed">>};
          exit:{noproc, _} -> {error, <<"database unavailable">>};
          _:_ -> {error, <<"Could not execute the MySQL statement">>}
    end.

%% Vendor errors contain arbitrary server text. Return only known categories.
query_failure({1146, _, _}) -> <<"missing table">>;
query_failure({1054, _, _}) -> <<"missing column">>;
query_failure({1064, _, _}) -> <<"invalid SQL">>;
query_failure({_, <<"23", _/binary>>, _}) -> <<"constraint violation">>;
query_failure({3819, _, _}) -> <<"constraint violation">>;
query_failure({_, <<"08", _/binary>>, _}) -> <<"database unavailable">>;
query_failure(busy) -> <<"database unavailable">>;
query_failure(_) -> <<"The MySQL statement failed">>.

parameter({0, _, _, _, _}) -> null;
parameter({1, Value, _, _, _}) -> Value;
parameter({2, _, Value, _, _}) -> Value;
parameter({3, _, _, Value, _}) -> Value;
parameter({4, _, _, _, Value}) -> case Value of true -> 1; false -> 0 end.

rows(Rows) ->
    [[value(Value) || Value <- row(Row)] || Row <- Rows].

row(Row) when is_tuple(Row) -> tuple_to_list(Row);
row(Row) -> Row.

value(null) -> {0, 0, 0.0, <<>>, false};
value(Value) when is_integer(Value) -> {1, Value, 0.0, <<>>, false};
value(Value) when is_float(Value) -> {2, 0, Value, <<>>, false};
value(Value) when is_binary(Value) -> {3, 0, 0.0, Value, false};
value(Value) when is_boolean(Value) -> {4, 0, 0.0, <<>>, Value};
value(_) -> error(unsupported_column_type).

%% Returning a Pooka Error must roll back. Never automatically replay callbacks,
%% since the callback may have performed work outside the database.
savepoint(Connection, Run) ->
    case get({?MODULE, transaction, Connection}) of
        true -> transaction(Connection, Run);
        _ -> {error, <<"A savepoint requires an active MySQL transaction">>}
    end.

transaction(Connection, Run) ->
    Marker = make_ref(),
    try mysql:transaction(Connection, fun() ->
        Scope = {?MODULE, transaction, Connection},
        Previous = put(Scope, true),
        try
            case Run() of
                {ok, _} = Success -> Success;
                {error, _} = Failure -> throw({Marker, Failure})
            end
        after
            case Previous of
                undefined -> erase(Scope);
                _ -> put(Scope, Previous)
            end
        end
    end, [], 0) of
        {atomic, {ok, _} = Success} -> Success;
        {aborted, {throw, {Marker, Failure}}} -> Failure;
        {aborted, _} -> {error, <<"The MySQL transaction was aborted">>}
    catch _:_ -> {error, <<"The MySQL transaction failed">>}
    end.
