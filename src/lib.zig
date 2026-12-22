const std = @import("std");
const c = @import("duckdb");
const maxminddb = @import("maxminddb");
const duckifier = @import("duckifier.zig");

extern const duckdb_ext_api: c.duckdb_ext_api_v1;
const api = &duckdb_ext_api;

const allocator = std.heap.c_allocator;
var io_instance: std.Io.Threaded = init: {
    var t: std.Io.Threaded = .init_single_threaded;
    t.allocator = allocator;
    break :init t;
};
const io: std.Io = io_instance.io();

// Real MMDB databases have at most ~15 top-level fields.
const max_mmdb_fields = 32;

// Creates, configures, and registers the read_mmdb() table function with DuckDB.
// This function is exported with C calling convention so it can be called from
// the C entrypoint in extension.c.
pub export fn register_read_function(conn: c.duckdb_connection) callconv(.c) c.duckdb_state {
    // Create an empty table function handle.
    var tf = api.duckdb_create_table_function.?();
    defer api.duckdb_destroy_table_function.?(&tf);

    // Users will call the function SELECT * FROM read_mmdb('/path/to/my.mmdb').
    api.duckdb_table_function_set_name.?(tf, "read_mmdb");

    // Declare VARCHAR parameters for the file path and optional network filter.
    var varchar_type = api.duckdb_create_logical_type.?(c.DUCKDB_TYPE_VARCHAR);
    defer api.duckdb_destroy_logical_type.?(&varchar_type);

    var bool_type = api.duckdb_create_logical_type.?(c.DUCKDB_TYPE_BOOLEAN);
    defer api.duckdb_destroy_logical_type.?(&bool_type);

    // Positional: file path to the mmdb database.
    api.duckdb_table_function_add_parameter.?(tf, varchar_type);
    // Optional named: network filter, e.g., read_mmdb('my.mmdb', network='1.0.0.0/8').
    api.duckdb_table_function_add_named_parameter.?(tf, "network", varchar_type);
    // Optional named: include empty records, e.g., read_mmdb('my.mmdb', include_empty=true).
    api.duckdb_table_function_add_named_parameter.?(tf, "include_empty", bool_type);

    // Wire up the required callbacks:
    // - bind: called during planning to declare the result schema
    // - init: called before scanning to set up the scan state
    // - function: called repeatedly during scanning to emit row batches
    api.duckdb_table_function_set_bind.?(tf, bindCallback);
    api.duckdb_table_function_set_init.?(tf, initCallback);
    api.duckdb_table_function_set_function.?(tf, scanCallback);
    api.duckdb_table_function_supports_projection_pushdown.?(tf, true);

    // Register the read_mmdb() table function with the DuckDB connection.
    return api.duckdb_register_table_function.?(conn, tf);
}

// BindData is stored during the bind phase and retrieved during the init phase.
const BindData = struct {
    // The file path passed as the first argument to read_mmdb('/my/path').
    // It's heap-allocated with a null terminator so it can be passed to C APIs.
    path: [:0]u8,
    // Null scans the whole database.
    network: ?maxminddb.Network,
    include_empty: bool,
    db_type: ?maxminddb.DatabaseType,
};

fn destroyBindData(ptr: ?*anyopaque) callconv(.c) void {
    if (ptr) |p| {
        const d: *BindData = @ptrCast(@alignCast(p));
        allocator.free(d.path);
        allocator.destroy(d);
    }
}

// The Bind callback is called once during query planning.
// Its job is to declare the return schema (column names and types) of the table function.
// Known database types get flattened record columns (projection pushdown).
// Unknown types get a single JSON VARCHAR column.
fn bindCallback(info: c.duckdb_bind_info) callconv(.c) void {
    // Retrieve the file path argument read_mmdb('/my/path') at index 0.
    var path_param = api.duckdb_bind_get_parameter.?(info, 0);
    defer api.duckdb_destroy_value.?(&path_param);
    if (api.duckdb_is_null_value.?(path_param)) {
        api.duckdb_bind_set_error.?(info, "path must not be NULL");
        return;
    }
    const path_cstr: [*c]u8 = api.duckdb_get_varchar.?(path_param);
    defer api.duckdb_free.?(path_cstr);
    const path: []const u8 = std.mem.span(path_cstr);

    // Parse optional network argument.
    var network: ?maxminddb.Network = null;
    var network_param = api.duckdb_bind_get_named_parameter.?(info, "network");
    if (network_param != null) {
        defer api.duckdb_destroy_value.?(&network_param);

        if (!api.duckdb_is_null_value.?(network_param)) {
            if (api.duckdb_get_varchar.?(network_param)) |network_cstr| {
                defer api.duckdb_free.?(network_cstr);
                const network_str: []const u8 = std.mem.span(network_cstr);

                network = maxminddb.Network.parse(network_str) catch {
                    api.duckdb_bind_set_error.?(info, "parsing network");
                    return;
                };
            }
        }
    }

    // Parse optional include_empty parameter.
    var include_empty = false;
    var include_empty_param = api.duckdb_bind_get_named_parameter.?(info, "include_empty");
    if (include_empty_param != null) {
        defer api.duckdb_destroy_value.?(&include_empty_param);

        if (!api.duckdb_is_null_value.?(include_empty_param)) {
            include_empty = api.duckdb_get_bool.?(include_empty_param);
        }
    }

    var db = maxminddb.Reader.mmap(allocator, io, path, .{}) catch |err| {
        api.duckdb_bind_set_error.?(info, @errorName(err).ptr);
        return;
    };
    defer db.close();

    const db_type = maxminddb.DatabaseType.new(db.metadata.database_type);

    // Column 0: IP network.
    var varchar_type = api.duckdb_create_logical_type.?(c.DUCKDB_TYPE_VARCHAR);
    defer api.duckdb_destroy_logical_type.?(&varchar_type);
    api.duckdb_bind_add_result_column.?(info, "network", varchar_type);

    if (db_type) |known_type| {
        // Columns 1..N: flattened record fields (enables projection pushdown).
        switch (known_type) {
            inline else => |dt| {
                const T = dt.recordType();
                const record_info = @typeInfo(T).@"struct";
                inline for (record_info.field_names, record_info.field_types) |name, FT| {
                    var col_type = duckifier.createDuckDBType(FT);
                    defer api.duckdb_destroy_logical_type.?(&col_type);
                    api.duckdb_bind_add_result_column.?(info, name, col_type);
                }
            },
        }
    } else {
        // Column 1: record as JSON for unknown database types.
        var json_type = api.duckdb_create_logical_type.?(c.DUCKDB_TYPE_VARCHAR);
        defer api.duckdb_destroy_logical_type.?(&json_type);
        api.duckdb_logical_type_set_alias.?(json_type, "JSON");
        api.duckdb_bind_add_result_column.?(info, "record", json_type);
    }

    // Hint the query planner with an upper bound on the number of rows.
    // node_count is the search tree size, not the exact number of data records.
    api.duckdb_bind_set_cardinality.?(info, db.metadata.node_count, false);

    const bind_data = allocator.create(BindData) catch {
        api.duckdb_bind_set_error.?(info, "allocate bind data");
        return;
    };

    bind_data.path = allocator.dupeSentinel(u8, path, 0) catch {
        api.duckdb_bind_set_error.?(info, "allocate db path");
        allocator.destroy(bind_data);
        return;
    };

    bind_data.network = network;

    bind_data.db_type = db_type;
    bind_data.include_empty = include_empty;

    api.duckdb_bind_set_bind_data.?(info, bind_data, destroyBindData);
}

// InitData is stored during the init phase and retrieved during the scan phase.
// It tracks whether all rows have been emitted so the scan knows when to stop.
fn InitData(comptime T: type) type {
    const is_json = T == maxminddb.any.Value;
    const num_fields: usize = if (is_json) 1 else @typeInfo(T).@"struct".field_names.len;
    const max_cols = num_fields + 1; // network + content columns

    return struct {
        db: maxminddb.Reader,
        cache: maxminddb.Cache(T),
        it: maxminddb.NetworkIterator,
        decode_options: maxminddb.Reader.DecodeOptions,
        // Maps output chunk vector position to original column index.
        projected_cols: [max_cols]c.idx_t,
        num_projected: c.idx_t,
        // Field names for projection pushdown filtering.
        field_names: maxminddb.Fields(num_fields),
        // Whether all rows have been emitted to DuckDB.
        done: bool,

        const Self = @This();

        fn destroy(ptr: ?*anyopaque) callconv(.c) void {
            if (ptr) |p| {
                const d: *Self = @ptrCast(@alignCast(p));
                d.cache.deinit();
                d.db.close();
                allocator.destroy(d);
            }
        }
    };
}

// The Init callback is called once before scanning starts.
// It's used to set up the scan state.
fn initCallback(info: c.duckdb_init_info) callconv(.c) void {
    const bind_ptr = api.duckdb_init_get_bind_data.?(info);
    const bind_data: *BindData = @ptrCast(@alignCast(bind_ptr));

    if (bind_data.db_type) |db_type| {
        switch (db_type) {
            inline else => |dt| {
                const T = dt.recordType();
                initTyped(T, info, bind_data);
            },
        }
    } else {
        initTyped(maxminddb.any.Value, info, bind_data);
    }
}

fn initTyped(comptime T: type, info: c.duckdb_init_info, bind_data: *BindData) void {
    const D = InitData(T);
    const is_json = T == maxminddb.any.Value;

    const init_data = allocator.create(D) catch {
        api.duckdb_init_set_error.?(info, "allocate init data");
        return;
    };

    init_data.db = maxminddb.Reader.mmap(allocator, io, bind_data.path, .{}) catch |err| {
        api.duckdb_init_set_error.?(info, @errorName(err).ptr);
        allocator.destroy(init_data);
        return;
    };

    // Read projected columns for projection pushdown.
    // Typed: build field names so the decoder skips non-projected record fields.
    // JSON: track whether the record column is projected (no per-field filtering).
    const num_projected = api.duckdb_init_get_column_count.?(info);
    init_data.num_projected = num_projected;

    var needs_record = false;
    init_data.field_names = .{};
    for (0..num_projected) |out_idx| {
        const col_idx = api.duckdb_init_get_column_index.?(info, out_idx);
        init_data.projected_cols[out_idx] = col_idx;

        if (is_json and col_idx > 0) {
            needs_record = true;
        }

        if (!is_json and col_idx > 0) {
            inline for (@typeInfo(T).@"struct".field_names, 0..) |name, idx| {
                if (idx == col_idx - 1) {
                    init_data.field_names.append(name) catch unreachable;
                }
            }
        }
    }

    init_data.cache = maxminddb.Cache(T).init(allocator, .{}) catch {
        api.duckdb_init_set_error.?(info, "allocate cache");
        init_data.db.close();
        allocator.destroy(init_data);
        return;
    };

    // Empty slice means no record fields projected, so we skip decoding entirely.
    // For JSON: null means decode all (when record column is projected).
    init_data.decode_options = .{
        .only = if (is_json and needs_record)
            null
        else
            init_data.field_names.items[0..init_data.field_names.len],
    };

    init_data.it = init_data.db.networks(bind_data.network, .{
        .include_empty_values = bind_data.include_empty,
    }) catch |err| {
        api.duckdb_init_set_error.?(info, @errorName(err).ptr);
        init_data.cache.deinit();
        init_data.db.close();
        allocator.destroy(init_data);
        return;
    };

    init_data.done = false;

    api.duckdb_init_set_init_data.?(info, init_data, D.destroy);
}

// The Scan callback is called repeatedly by DuckDB to get the next batch of rows.
// Each call should fill the output chunk with up to STANDARD_VECTOR_SIZE rows.
// When there are no more rows, set the chunk size to 0 to signal completion.
fn scanCallback(info: c.duckdb_function_info, output: c.duckdb_data_chunk) callconv(.c) void {
    const bind_ptr = api.duckdb_function_get_bind_data.?(info);
    const bind_data: *BindData = @ptrCast(@alignCast(bind_ptr));

    if (bind_data.db_type) |db_type| {
        switch (db_type) {
            inline else => |dt| {
                const T = dt.recordType();
                scanTyped(T, info, output);
            },
        }
    } else {
        scanJSON(info, output);
    }
}

fn scanTyped(comptime T: type, info: c.duckdb_function_info, output: c.duckdb_data_chunk) void {
    const D = InitData(T);
    const max_cols = @typeInfo(T).@"struct".field_names.len + 1;

    const init_ptr = api.duckdb_function_get_init_data.?(info);
    const init_data: *D = @ptrCast(@alignCast(init_ptr));

    if (init_data.done) {
        api.duckdb_data_chunk_set_size.?(output, 0);
        return;
    }

    // Resolve output vectors once before the row loop.
    var net_vec: ?c.duckdb_vector = null;
    var field_vecs: [max_cols]c.duckdb_vector = undefined;
    var field_col_idxs: [max_cols]c.idx_t = undefined;
    var num_fields: usize = 0;

    for (0..init_data.num_projected) |out_idx| {
        const col_idx = init_data.projected_cols[out_idx];
        const vec = api.duckdb_data_chunk_get_vector.?(output, out_idx);
        if (col_idx == 0) {
            net_vec = vec;
        } else {
            field_vecs[num_fields] = vec;
            field_col_idxs[num_fields] = col_idx;
            num_fields += 1;
        }
    }

    var i: u64 = 0;
    var buf: [64]u8 = undefined;
    const chunk_size: u64 = api.duckdb_vector_size.?();
    while (i < chunk_size) : (i += 1) {
        const result = init_data.it.next() catch |err| {
            api.duckdb_function_set_error.?(info, @errorName(err).ptr);
            return;
        } orelse {
            init_data.done = true;
            break;
        };

        if (net_vec) |vec| {
            const net_str = std.mem.print(&buf, "{f}", .{result.network}) catch |err| {
                api.duckdb_function_set_error.?(info, @errorName(err).ptr);
                return;
            };

            api.duckdb_vector_assign_string_element_len.?(vec, i, net_str.ptr, net_str.len);
        }

        // Skip decoding when only the network column is projected.
        if (num_fields > 0) {
            const value = init_data.cache.decode(
                &init_data.db,
                result,
                init_data.decode_options,
            ) catch |err| {
                api.duckdb_function_set_error.?(info, @errorName(err).ptr);
                return;
            };

            for (0..num_fields) |j| {
                duckifier.writeRecordField(T, value, field_vecs[j], i, field_col_idxs[j] - 1);
            }
        }
    }

    api.duckdb_data_chunk_set_size.?(output, i);
}

fn scanJSON(info: c.duckdb_function_info, output: c.duckdb_data_chunk) void {
    const D = InitData(maxminddb.any.Value);

    const init_ptr = api.duckdb_function_get_init_data.?(info);
    const init_data: *D = @ptrCast(@alignCast(init_ptr));

    if (init_data.done) {
        api.duckdb_data_chunk_set_size.?(output, 0);
        return;
    }

    // Resolve output vectors once before the row loop.
    var net_vec: ?c.duckdb_vector = null;
    var rec_vec: ?c.duckdb_vector = null;

    for (0..init_data.num_projected) |out_idx| {
        const col_idx = init_data.projected_cols[out_idx];
        const vec = api.duckdb_data_chunk_get_vector.?(output, out_idx);
        if (col_idx == 0) {
            net_vec = vec;
        } else {
            rec_vec = vec;
        }
    }

    var net_buf: [64]u8 = undefined;
    // Grows to the largest record in the batch and is reused for every row.
    var json: std.Io.Writer.Allocating = .init(allocator);
    defer json.deinit();

    var i: u64 = 0;
    const chunk_size: u64 = api.duckdb_vector_size.?();
    while (i < chunk_size) : (i += 1) {
        const result = init_data.it.next() catch |err| {
            api.duckdb_function_set_error.?(info, @errorName(err).ptr);
            return;
        } orelse {
            init_data.done = true;
            break;
        };

        if (net_vec) |vec| {
            const net_str = std.mem.print(&net_buf, "{f}", .{result.network}) catch |err| {
                api.duckdb_function_set_error.?(info, @errorName(err).ptr);
                return;
            };

            api.duckdb_vector_assign_string_element_len.?(vec, i, net_str.ptr, net_str.len);
        }

        // Skip decoding when only the network column is projected.
        if (rec_vec) |vec| {
            const value = init_data.cache.decode(
                &init_data.db,
                result,
                init_data.decode_options,
            ) catch |err| {
                api.duckdb_function_set_error.?(info, @errorName(err).ptr);
                return;
            };

            json.clearRetainingCapacity();
            value.format(&json.writer) catch |err| {
                api.duckdb_function_set_error.?(info, @errorName(err).ptr);
                return;
            };
            const s = json.written();
            api.duckdb_vector_assign_string_element_len.?(vec, i, s.ptr, s.len);
        }
    }

    api.duckdb_data_chunk_set_size.?(output, i);
}

// Creates a flat struct type that prepends a network field to db record fields.
fn LookupResult(comptime T: type) type {
    const record_info = @typeInfo(T).@"struct";
    const n = record_info.field_names.len;

    var names: [n + 1][]const u8 = undefined;
    var types: [n + 1]type = undefined;

    names[0] = "network";
    types[0] = []const u8;

    for (record_info.field_names, record_info.field_types, 0..) |name, FT, i| {
        names[i + 1] = name;
        types[i + 1] = FT;
    }

    return @Struct(.auto, null, &names, &types, &@splat(.{}));
}

// LookupState keeps a lookup function's database open between batches of rows.
// DuckDB creates one per thread for each function call in a query
// and destroys it when the query ends.
const LookupState = struct {
    db: ?maxminddb.Reader = null,
    // The path that db was opened from.
    path: std.ArrayList(u8) = .empty,

    fn init(info: c.duckdb_init_info) callconv(.c) void {
        const self = allocator.create(LookupState) catch {
            api.duckdb_scalar_function_init_set_error.?(info, "OutOfMemory");
            return;
        };

        self.* = .{};
        api.duckdb_scalar_function_init_set_state.?(info, self, destroy);
    }

    fn destroy(ptr: ?*anyopaque) callconv(.c) void {
        const self: *LookupState = @ptrCast(@alignCast(ptr orelse return));
        if (self.db) |*d| {
            d.close();
        }

        self.path.deinit(allocator);
        allocator.destroy(self);
    }

    fn get(info: c.duckdb_function_info) *LookupState {
        return @ptrCast(@alignCast(api.duckdb_scalar_function_get_state.?(info)));
    }

    // Returns the database at path.
    // It opens the database only when the path changes.
    // If the open fails, the next call tries again.
    fn open(self: *LookupState, path: []const u8) !*maxminddb.Reader {
        if (self.db) |*d| {
            if (std.mem.eql(u8, path, self.path.items)) {
                return d;
            }

            d.close();

            self.db = null;
        }

        self.path.clearRetainingCapacity();
        try self.path.appendSlice(allocator, path);

        self.db = try maxminddb.Reader.mmap(allocator, io, path, .{});

        return &self.db.?;
    }
};

pub export fn register_lookup_functions(conn: c.duckdb_connection) callconv(.c) c.duckdb_state {
    var varchar_type = api.duckdb_create_logical_type.?(c.DUCKDB_TYPE_VARCHAR);
    defer api.duckdb_destroy_logical_type.?(&varchar_type);

    // Register one function per database type, e.g., geolite_city(path, ip, fields).
    inline for (comptime std.meta.tags(maxminddb.DatabaseType)) |dt| {
        const T = dt.recordType();

        var f = api.duckdb_create_scalar_function.?();
        defer api.duckdb_destroy_scalar_function.?(&f);

        api.duckdb_scalar_function_set_name.?(f, @tagName(dt));
        api.duckdb_scalar_function_add_parameter.?(f, varchar_type); // path
        api.duckdb_scalar_function_add_parameter.?(f, varchar_type); // ip
        api.duckdb_scalar_function_add_parameter.?(f, varchar_type); // fields

        var return_type = duckifier.createDuckDBType(LookupResult(T));
        defer api.duckdb_destroy_logical_type.?(&return_type);
        api.duckdb_scalar_function_set_return_type.?(f, return_type);

        api.duckdb_scalar_function_set_function.?(f, lookupCallback(T));
        api.duckdb_scalar_function_set_init.?(f, LookupState.init);

        if (api.duckdb_register_scalar_function.?(conn, f) == c.DuckDBError) {
            return c.DuckDBError;
        }
    }

    // Register mmdb_record(path, ip, fields) to lookup in any MMDB file.
    // It returns JSON since any.Value is recursive
    // and can't be mapped to a fixed DuckDB type.
    var f = api.duckdb_create_scalar_function.?();
    defer api.duckdb_destroy_scalar_function.?(&f);

    api.duckdb_scalar_function_set_name.?(f, "mmdb_record");
    api.duckdb_scalar_function_add_parameter.?(f, varchar_type); // path
    api.duckdb_scalar_function_add_parameter.?(f, varchar_type); // ip
    api.duckdb_scalar_function_add_parameter.?(f, varchar_type); // fields

    var json_type = api.duckdb_create_logical_type.?(c.DUCKDB_TYPE_VARCHAR);
    defer api.duckdb_destroy_logical_type.?(&json_type);
    api.duckdb_logical_type_set_alias.?(json_type, "JSON");
    api.duckdb_scalar_function_set_return_type.?(f, json_type);

    api.duckdb_scalar_function_set_function.?(f, lookupAnyCallback);
    api.duckdb_scalar_function_set_init.?(f, LookupState.init);

    if (api.duckdb_register_scalar_function.?(conn, f) == c.DuckDBError) {
        return c.DuckDBError;
    }

    return c.DuckDBSuccess;
}

// Returns a scalar function callback for a specific record type.
fn lookupCallback(comptime T: type) c.duckdb_scalar_function_t {
    return struct {
        const R = LookupResult(T);
        const record_info = @typeInfo(T).@"struct";
        const Fields = maxminddb.Fields(record_info.field_names.len);

        // Parses the fields parameter (empty requests all fields).
        // Sets the function error and returns null if a name is not a record field.
        fn parseFields(info: c.duckdb_function_info, str: []const u8) ?Fields {
            const field_names = Fields.parse(str, ',') catch |err| {
                api.duckdb_scalar_function_set_error.?(info, @errorName(err).ptr);
                return null;
            };

            if (field_names.unknown(T)) |name| {
                var msg: [128]u8 = undefined;
                const text = std.mem.printSentinel(
                    &msg,
                    "unknown field: {s}",
                    .{name},
                    0,
                ) catch "unknown field";
                api.duckdb_scalar_function_set_error.?(info, text.ptr);
                return null;
            }

            return field_names;
        }

        fn callback(
            info: c.duckdb_function_info,
            input: c.duckdb_data_chunk,
            output: c.duckdb_vector,
        ) callconv(.c) void {
            const input_size = api.duckdb_data_chunk_get_size.?(input);
            if (input_size == 0) {
                return;
            }

            const path_vec = api.duckdb_data_chunk_get_vector.?(input, 0);
            const ip_vec = api.duckdb_data_chunk_get_vector.?(input, 1);
            const fields_vec = api.duckdb_data_chunk_get_vector.?(input, 2);

            const path_data: [*]c.duckdb_string_t = @ptrCast(@alignCast(
                api.duckdb_vector_get_data.?(path_vec),
            ));
            const ip_data: [*]c.duckdb_string_t = @ptrCast(@alignCast(
                api.duckdb_vector_get_data.?(ip_vec),
            ));
            const fields_data: [*]c.duckdb_string_t = @ptrCast(@alignCast(
                api.duckdb_vector_get_data.?(fields_vec),
            ));

            // We should parse the fields again only when they change.
            // An empty string and empty Fields both request all fields.
            // requested[i] is true if the fields parameter asks for record field i.
            var current_fields: []const u8 = "";
            var field_names: Fields = .{};
            var requested: [record_info.field_names.len]bool = @splat(true);

            const state = LookupState.get(info);

            var arena = std.heap.ArenaAllocator.init(allocator);
            defer arena.deinit();
            const arena_allocator = arena.allocator();

            var i: u64 = 0;
            var buf: [64]u8 = undefined;
            while (i < input_size) : (i += 1) {
                // A NULL argument makes the row NULL.
                if (duckifier.hasNull(input, i)) {
                    duckifier.writeNull(R, output, i);
                    continue;
                }

                const row_fields = duckifier.readString(&fields_data[i]);

                if (!std.mem.eql(u8, row_fields, current_fields)) {
                    field_names = parseFields(info, row_fields) orelse return;
                    inline for (record_info.field_names, 0..) |name, idx| {
                        requested[idx] = field_names.matches(name);
                    }

                    current_fields = row_fields;
                }

                const db = state.open(duckifier.readString(&path_data[i])) catch |err| {
                    api.duckdb_scalar_function_set_error.?(info, @errorName(err).ptr);
                    return;
                };

                const ip_str = duckifier.readString(&ip_data[i]);

                const ip = std.Io.net.IpAddress.parse(ip_str, 0) catch {
                    duckifier.writeNull(R, output, i);
                    continue;
                };

                _ = arena.reset(.retain_capacity);

                const result = db.query(
                    T,
                    arena_allocator,
                    ip,
                    .{
                        .only = field_names.only(),
                        .include_empty_values = false,
                    },
                ) catch |err| {
                    api.duckdb_scalar_function_set_error.?(info, @errorName(err).ptr);
                    return;
                } orelse {
                    duckifier.writeNull(R, output, i);
                    continue;
                };

                const net_str = std.mem.print(&buf, "{f}", .{result.network}) catch |err| {
                    api.duckdb_scalar_function_set_error.?(info, @errorName(err).ptr);
                    return;
                };

                // Child 0 of the result struct is the network, then the record fields follow.
                const net_vec = api.duckdb_struct_vector_get_child.?(output, 0);
                duckifier.writeValue([]const u8, net_str, net_vec, i);

                inline for (record_info.field_names, record_info.field_types, 0..) |name, FT, idx| {
                    const child_vec = api.duckdb_struct_vector_get_child.?(output, idx + 1);
                    // Fields that the fields parameter does not request are NULL, not their default values.
                    if (requested[idx]) {
                        duckifier.writeValue(FT, @field(result.value, name), child_vec, i);
                    } else {
                        duckifier.writeNull(FT, child_vec, i);
                    }
                }
            }
        }
    }.callback;
}

// Scalar function callback for mmdb_record(path, ip, fields).
// Decodes any MMDB record as any.Value and returns JSON as VARCHAR.
fn lookupAnyCallback(
    info: c.duckdb_function_info,
    input: c.duckdb_data_chunk,
    output: c.duckdb_vector,
) callconv(.c) void {
    const input_size = api.duckdb_data_chunk_get_size.?(input);
    if (input_size == 0) {
        return;
    }

    const path_vec = api.duckdb_data_chunk_get_vector.?(input, 0);
    const ip_vec = api.duckdb_data_chunk_get_vector.?(input, 1);
    const fields_vec = api.duckdb_data_chunk_get_vector.?(input, 2);

    const path_data: [*]c.duckdb_string_t = @ptrCast(@alignCast(
        api.duckdb_vector_get_data.?(path_vec),
    ));
    const ip_data: [*]c.duckdb_string_t = @ptrCast(@alignCast(
        api.duckdb_vector_get_data.?(ip_vec),
    ));
    const fields_data: [*]c.duckdb_string_t = @ptrCast(@alignCast(
        api.duckdb_vector_get_data.?(fields_vec),
    ));

    // We should parse the fields again only when they change.
    // An empty string and empty Fields both request all fields.
    var current_fields: []const u8 = "";
    var field_names: maxminddb.Fields(max_mmdb_fields) = .{};

    const state = LookupState.get(info);

    // Grows to the largest record in the batch and is reused for every row.
    var json: std.Io.Writer.Allocating = .init(allocator);
    defer json.deinit();

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const arena_allocator = arena.allocator();

    var i: u64 = 0;
    while (i < input_size) : (i += 1) {
        // A NULL argument makes the row NULL.
        if (duckifier.hasNull(input, i)) {
            duckifier.writeNull([]const u8, output, i);
            continue;
        }

        const row_fields = duckifier.readString(&fields_data[i]);

        if (!std.mem.eql(u8, row_fields, current_fields)) {
            field_names = maxminddb.Fields(max_mmdb_fields).parse(row_fields, ',') catch |err| {
                api.duckdb_scalar_function_set_error.?(info, @errorName(err).ptr);
                return;
            };

            current_fields = row_fields;
        }

        const db = state.open(duckifier.readString(&path_data[i])) catch |err| {
            api.duckdb_scalar_function_set_error.?(info, @errorName(err).ptr);
            return;
        };

        const ip_str = duckifier.readString(&ip_data[i]);

        const ip = std.Io.net.IpAddress.parse(ip_str, 0) catch {
            duckifier.writeNull([]const u8, output, i);
            continue;
        };

        _ = arena.reset(.retain_capacity);

        const result = db.query(
            maxminddb.any.Value,
            arena_allocator,
            ip,
            .{
                .only = field_names.only(),
                .include_empty_values = false,
            },
        ) catch |err| {
            api.duckdb_scalar_function_set_error.?(info, @errorName(err).ptr);
            return;
        } orelse {
            duckifier.writeNull([]const u8, output, i);
            continue;
        };

        json.clearRetainingCapacity();
        result.value.format(&json.writer) catch |err| {
            api.duckdb_scalar_function_set_error.?(info, @errorName(err).ptr);
            return;
        };
        const s = json.written();
        api.duckdb_vector_assign_string_element_len.?(output, i, s.ptr, s.len);
    }
}
