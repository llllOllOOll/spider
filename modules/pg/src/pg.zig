//! PostgreSQL for an app (`spider.pg`, opt-in with `-Dpg=true`): one
//! connection pool per process, opened by `init`, then `query`, `queryOne`,
//! `queryExecute`, `begin` and `transaction` from anywhere. Rows come back
//! as structs whose fields are matched to columns by name.
const std = @import("std");
const pg_lib = @import("pg");
const env = @import("spider").env;

// internal: the migrations of modules, called by the server's
// migrate/check (see migrations.zig).
pub const migrations = @import("migrations.zig");

/// Makes the database the tests of an app run on, empty each time.
pub const resetTestDatabase = @import("test_database.zig").resetTestDatabase;

/// What `array` returns: a list of values to pass as one query parameter.
pub fn ArrayParameter(comptime T: type) type {
    return struct {
        values: []const T,
        type_name: []const u8,

        // internal: `array` builds it.
        pub fn init(values: []const T, type_name: []const u8) @This() {
            return .{
                .values = values,
                .type_name = type_name,
            };
        }
    };
}

/// A list of values as one parameter, for `= ANY($1)`. `values` is not
/// copied: it must stay valid until the query call returns. A plain slice
/// passed as the parameter does the same.
///
/// ```zig
/// const ids = [_]i32{ 2, 4, 9 };
/// const posts = try spider.pg.query(
///     Post,
///     c.arena,
///     "SELECT id, title FROM posts WHERE id = ANY($1)",
///     .{spider.pg.array(i32, &ids)},
/// );
/// ```
pub fn array(comptime T: type, values: []const T) ArrayParameter(T) {
    // Determine PostgreSQL type name
    const type_name = switch (T) {
        i16 => "smallint",
        i32 => "integer",
        i64 => "bigint",
        f32 => "real",
        f64 => "double precision",
        bool => "boolean",
        []const u8, []u8 => "text",
        else => "text", // fallback
    };

    return ArrayParameter(T).init(values, type_name);
}

/// The options of `init`. A field left null comes from the environment
/// (the `.env` files included), then from a built-in default.
pub const DbConfig = struct {
    /// Server address. null: `PG_HOST`, or "localhost".
    host: ?[]const u8 = null,
    /// Server port. null: `PG_PORT`, or 5432.
    port: ?u16 = null,
    /// Database name. null: `PG_DB`, or "spider_db".
    database: ?[]const u8 = null,
    /// null: `PG_USER`, or "spider".
    user: ?[]const u8 = null,
    /// null: `PG_PASSWORD`, or "spider".
    password: ?[]const u8 = null,
    /// Connections kept open. null: 10 (no variable is read).
    pool_size: ?usize = null,
    /// What typed mapping does with a column missing from the result or a
    /// NULL in a non-optional field (fields with a declared default use it
    /// either way). `.fail` returns error.ColumnMissing / error.UnexpectedNull;
    /// `.warn` logs it (once per field) and keeps the old zero value (0, "",
    /// false) — a migration aid for code written against the old silent
    /// behavior. Under `.warn` a value that cannot be decoded into its field
    /// (error.TypeMismatch, error.IntegerOverflow, error.InvalidEnumValue) is
    /// logged and becomes the zero value too.
    mapping: MappingMode = .fail,
    /// How many prepared statements each connection keeps, by SQL text.
    /// A query run again on the same connection skips parsing and planning
    /// (a query with joins: ~3.8 ms down to ~1 ms). null: `PG_STATEMENT_CACHE`,
    /// or 256. 0 turns it off: needed behind PgBouncer in transaction mode
    /// without `max_prepared_statements`. After a migration changes a table a
    /// cached statement reads, Postgres refuses it ("cached plan must not
    /// change result type"): the statement is prepared again and the query
    /// run once more, unless it was inside a transaction, which Postgres
    /// has then aborted.
    statement_cache: ?u16 = null,
    /// Longest wait for a free connection, in milliseconds; past it the
    /// call fails with error.QueueTimeout (a 503). null: `PG_POOL_TIMEOUT_MS`,
    /// or 10000.
    pool_timeout_ms: ?u32 = null,
    /// The wait for a free connection the pool aims for, in milliseconds.
    /// When even the shortest wait of a whole `queue_interval_ms` was longer,
    /// the database is not keeping up: from then on a call that has waited
    /// more than twice this fails at once with error.QueueTimeout instead of
    /// queueing, so a slow database turns into quick 503s rather than
    /// requests piling up in memory. null: `PG_QUEUE_TARGET_MS`, or 50.
    queue_target_ms: ?u32 = null,
    /// The window over which the shortest wait is compared with
    /// `queue_target_ms`, in milliseconds. null: `PG_QUEUE_INTERVAL_MS`, or 2000.
    queue_interval_ms: ?u32 = null,
    /// Postgres cancels a statement that runs longer, in milliseconds, and
    /// the call fails with error.QueryCanceled (a 503). Set on each
    /// connection when it opens. Migrations run without it. 0: no limit
    /// (Postgres's default). null: `PG_STATEMENT_TIMEOUT_MS`, or 15000. Behind
    /// PgBouncer, which refuses unknown startup parameters, set 0 or list
    /// `statement_timeout` in its `ignore_startup_parameters`.
    statement_timeout_ms: ?u32 = null,
};

/// The values of `DbConfig.mapping`: see that field.
pub const MappingMode = enum { fail, warn };

var db_pool: ?*pg_lib.Pool = null;
var mapping_mode: MappingMode = .fail;
var statement_cache: u16 = 0;
var db_allocator: ?std.mem.Allocator = null;
// The startup parameters every connection opens with (statement_timeout):
// the pool reads them again when it reopens a connection.
var startup_parameters: ?std.StringHashMap([]const u8) = null;
var statement_timeout_text: [16]u8 = undefined;

fn getEnv(key: []const u8, default: []const u8) []const u8 {
    return env.getOr(key, default);
}

fn getEnvU32(key: []const u8, default: u32) u32 {
    const val = env.get(key) orelse return default;
    return std.fmt.parseInt(u32, val, 10) catch default;
}

fn getEnvInt(key: []const u8, default: u16) u16 {
    const val = env.get(key) orelse return default;
    return std.fmt.parseInt(u16, val, 10) catch default;
}

/// Opens the connection pool. Call it once at startup, before any query,
/// and `deinit()` at exit. `allocator` and `io` must outlive the pool.
///
/// A connection that can't be opened is tried five times in all, waiting
/// 1, 2, 4 and 8 seconds, then the error is returned. An answer from
/// Postgres itself (wrong password, unknown database) is logged and returned
/// at once as error.PG.
///
/// ```zig
/// try spider.pg.init(allocator, io, .{});
/// defer spider.pg.deinit();
/// ```
pub fn init(allocator: std.mem.Allocator, io: std.Io, overrides: DbConfig) !void {
    db_allocator = allocator;
    mapping_mode = overrides.mapping;
    env.autoLoad(allocator);

    const host = overrides.host orelse getEnv("PG_HOST", "localhost");
    const port = overrides.port orelse getEnvInt("PG_PORT", 5432);
    const user = overrides.user orelse getEnv("PG_USER", "spider");
    const password = overrides.password orelse getEnv("PG_PASSWORD", "spider");
    const database = overrides.database orelse getEnv("PG_DB", "spider_db");
    const pool_size: u16 = @intCast(overrides.pool_size orelse 10);
    statement_cache = overrides.statement_cache orelse getEnvInt("PG_STATEMENT_CACHE", 256);

    const statement_timeout_ms = overrides.statement_timeout_ms orelse getEnvU32("PG_STATEMENT_TIMEOUT_MS", 15_000);
    if (statement_timeout_ms > 0) {
        var params: std.StringHashMap([]const u8) = .init(allocator);
        errdefer params.deinit();
        const text = std.fmt.bufPrint(&statement_timeout_text, "{d}", .{statement_timeout_ms}) catch unreachable;
        try params.put("statement_timeout", text);
        startup_parameters = params;
    }
    errdefer freeStartupParameters();

    const opts = pg_lib.Pool.Opts{
        .size = pool_size,
        .auth = .{
            .username = user,
            .password = password,
            .database = database,
            .startup_parameters = startup_parameters,
        },
        .connect = .{
            .host = host,
            .port = port,
        },
        .timeout = overrides.pool_timeout_ms orelse getEnvU32("PG_POOL_TIMEOUT_MS", 10_000),
        .queue_target = overrides.queue_target_ms orelse getEnvU32("PG_QUEUE_TARGET_MS", 50),
        .queue_interval = overrides.queue_interval_ms orelse getEnvU32("PG_QUEUE_INTERVAL_MS", 2000),
    };

    var pg_err_msg: ?[]const u8 = null;
    defer if (pg_err_msg) |msg| allocator.free(msg);

    var attempt: usize = 0;
    var delay_ms: i64 = 1000;
    while (attempt < 5) : (attempt += 1) {
        db_pool = pg_lib.Pool.init(io, allocator, opts, &pg_err_msg) catch |err| {
            if (err == error.PG) {
                if (pg_err_msg) |msg| {
                    std.log.err("pg: {s}", .{msg});
                }
                return err;
            }
            if (attempt < 4) {
                std.log.warn("pg: connect attempt {d}/5 failed, retrying in {d}ms", .{ attempt + 1, delay_ms });
                try std.Io.sleep(io, std.Io.Duration.fromMilliseconds(delay_ms), .real);
                delay_ms *= 2;
                continue;
            }
            std.log.err("pg: connection failed after 5 attempts", .{});
            return err;
        };
        std.log.info("pg: connected ({d} connections)", .{pool_size});
        break;
    }
}

// internal: whether init() opened the pool (the module migrations check it
// before touching the database).
pub fn isInitialized() bool {
    return db_pool != null;
}

/// Closes the pool. No query may run after it.
pub fn deinit() void {
    if (db_pool) |p| {
        p.deinit();
        db_pool = null;
    }
    freeStartupParameters();
    db_allocator = null;
}

fn freeStartupParameters() void {
    if (startup_parameters) |*params| params.deinit();
    startup_parameters = null;
}

// internal: query() on a connection taken with acquireConn() (migrations.zig
// runs a migration that cannot be in a transaction on one connection, under
// a session lock).
pub fn queryOn(conn: *pg_lib.Conn, comptime T: type, arena: std.mem.Allocator, sql: []const u8, params: anytype) !QueryResult(T) {
    return execTyped(conn, T, arena, sql, params);
}

// internal: queryOne() on a connection taken with acquireConn().
pub fn queryOneOn(conn: *pg_lib.Conn, comptime T: type, arena: std.mem.Allocator, sql: []const u8, params: anytype) !?T {
    return execTypedOne(conn, T, arena, sql, params);
}

// internal: a raw driver connection from the pool; apps use query() or begin().
pub fn acquireConn() !*pg_lib.Conn {
    return db_pool.?.acquire();
}

// internal: gives back a connection taken with acquireConn().
pub fn releaseConn(conn: *pg_lib.Conn) void {
    db_pool.?.release(conn);
}

/// What `query(T, ...)` returns: nothing for `void`, one value for `i32`
/// and `i64`, a slice `[]T` for a struct.
pub fn QueryResult(comptime T: type) type {
    return switch (T) {
        void => void,
        i32, i64 => T,
        else => []T,
    };
}

// ── Errors ──────────────────────────────────────────────────────────────────

/// Postgres failures, by SQLSTATE class. `error.PG` remains for codes not
/// listed here. Use `lastError()` in the catch for message/detail/constraint.
pub const DbError = error{
    UniqueViolation, // 23505
    ForeignKeyViolation, // 23503
    NotNullViolation, // 23502
    CheckViolation, // 23514
    ExclusionViolation, // 23P01
    IntegrityConstraintViolation, // other 23xxx
    InvalidTextRepresentation, // 22P02 (e.g. "abc"::uuid)
    StringDataRightTruncation, // 22001
    NumericValueOutOfRange, // 22003
    InvalidDatetimeFormat, // 22007
    DatetimeFieldOverflow, // 22008
    DivisionByZero, // 22012
    DataException, // other 22xxx
    SerializationFailure, // 40001
    DeadlockDetected, // 40P01
    LockNotAvailable, // 55P03
    QueryCanceled, // 57014
    UndefinedTable, // 42P01
    UndefinedColumn, // 42703
    UndefinedFunction, // 42883
    SqlSyntaxError, // 42601
    InsufficientPrivilege, // 42501
    RaisedException, // P0001 (RAISE EXCEPTION in plpgsql / triggers)
    PG,
};

/// Typed-mapping failures: what a row can fail to give a struct.
/// error.ColumnMissing: no column with the field's name. error.UnexpectedNull:
/// a NULL where the field is neither optional nor has a default.
/// error.TypeMismatch: the column's type cannot become the field's type (a
/// timestamp into an integer, 1.5 into an integer, a date before year 1 into
/// a string). error.IntegerOverflow: the number does not fit the field.
/// See `DbConfig.mapping`. An unknown enum label is error.InvalidEnumValue,
/// which is not part of this set.
pub const MappingError = error{ ColumnMissing, UnexpectedNull, TypeMismatch, IntegerOverflow };

// internal: the DbError for a SQLSTATE; pub for the tests.
pub fn errorForCode(code: []const u8) DbError {
    const eq = std.mem.eql;
    if (eq(u8, code, "23505")) return error.UniqueViolation;
    if (eq(u8, code, "23503")) return error.ForeignKeyViolation;
    if (eq(u8, code, "23502")) return error.NotNullViolation;
    if (eq(u8, code, "23514")) return error.CheckViolation;
    if (eq(u8, code, "23P01")) return error.ExclusionViolation;
    if (eq(u8, code, "22P02")) return error.InvalidTextRepresentation;
    if (eq(u8, code, "22001")) return error.StringDataRightTruncation;
    if (eq(u8, code, "22003")) return error.NumericValueOutOfRange;
    if (eq(u8, code, "22007")) return error.InvalidDatetimeFormat;
    if (eq(u8, code, "22008")) return error.DatetimeFieldOverflow;
    if (eq(u8, code, "22012")) return error.DivisionByZero;
    if (eq(u8, code, "40001")) return error.SerializationFailure;
    if (eq(u8, code, "40P01")) return error.DeadlockDetected;
    if (eq(u8, code, "55P03")) return error.LockNotAvailable;
    if (eq(u8, code, "57014")) return error.QueryCanceled;
    if (eq(u8, code, "42P01")) return error.UndefinedTable;
    if (eq(u8, code, "42703")) return error.UndefinedColumn;
    if (eq(u8, code, "42883")) return error.UndefinedFunction;
    if (eq(u8, code, "42601")) return error.SqlSyntaxError;
    if (eq(u8, code, "42501")) return error.InsufficientPrivilege;
    if (eq(u8, code, "P0001")) return error.RaisedException;
    if (std.mem.startsWith(u8, code, "23")) return error.IntegrityConstraintViolation;
    if (std.mem.startsWith(u8, code, "22")) return error.DataException;
    return error.PG;
}

/// True when `err` is one of the errors of `DbError`: a failure reported by
/// Postgres itself, as opposed to a mapping error or a lost connection.
pub fn isDbError(err: anyerror) bool {
    inline for (@typeInfo(DbError).error_set.error_names.?) |name| {
        if (err == @field(anyerror, name)) return true;
    }
    return false;
}

/// Details of the last Postgres error raised on this thread, as `lastError`
/// returns them. The strings live in a per-thread buffer of 2048 bytes
/// (longer texts are cut) that the next Postgres error on the thread
/// overwrites: copy what must be kept.
pub const ErrorInfo = struct {
    /// The SQLSTATE, e.g. "23505".
    code: []const u8,
    message: []const u8,
    /// Can contain row values: not for end users.
    detail: ?[]const u8,
    constraint: ?[]const u8,
    table: ?[]const u8,
    column: ?[]const u8,
};

const ErrorStore = struct {
    buf: [2048]u8 = undefined,
    len: usize = 0,
    info: ErrorInfo = undefined,
    set: bool = false,

    fn keep(self: *ErrorStore, v: []const u8) []const u8 {
        const n = @min(v.len, self.buf.len - self.len);
        @memcpy(self.buf[self.len..][0..n], v[0..n]);
        defer self.len += n;
        return self.buf[self.len..][0..n];
    }
    fn keepOpt(self: *ErrorStore, v: ?[]const u8) ?[]const u8 {
        return if (v) |x| self.keep(x) else null;
    }
};

threadlocal var last_error: ErrorStore = .{};

/// Details (SQLSTATE, message, detail, constraint, table, column) of the
/// Postgres error that the pg.* call which just failed returned. Read it in
/// the `catch`, before any other I/O: it is per-thread and the next failing
/// call on this thread replaces it. `detail` can contain row values (e.g. an
/// email in a unique violation) — don't show it to end users.
///
/// null while no Postgres error happened on this thread. It is only set by
/// a `DbError`, and a call that succeeds does not clear it: after a mapping
/// error or a connection error it still holds the previous Postgres error.
pub fn lastError() ?ErrorInfo {
    return if (last_error.set) last_error.info else null;
}

fn recordError(e: anytype) void {
    last_error = .{};
    last_error.info = .{
        .code = last_error.keep(e.code),
        .message = last_error.keep(e.message),
        .detail = last_error.keepOpt(e.detail),
        .constraint = last_error.keepOpt(e.constraint),
        .table = last_error.keepOpt(e.table),
        .column = last_error.keepOpt(e.column),
    };
    last_error.set = true;
}

/// Every Postgres failure goes through here: records lastError(), logs ONE
/// line (warn for data/constraint classes 22/23 — usually bad input — err
/// otherwise; `detail` only at debug since it can carry personal data) and
/// returns the typed error. Non-PG errors (connection, OOM...) pass through.
// internal: turns a driver error into the typed one, logging the server's
// message; migrations.zig uses it too.
pub fn fail(conn: *pg_lib.Conn, err: anyerror) anyerror {
    if (err != error.PG) return err;
    const e = conn.err orelse return err;
    recordError(e);
    const typed = errorForCode(e.code);
    const client_class = std.mem.startsWith(u8, e.code, "22") or std.mem.startsWith(u8, e.code, "23");
    if (client_class) {
        std.log.warn("[pg] {s} {s}: {s}{s}{s}", .{ e.code, @errorName(typed), e.message, if (e.constraint != null) " constraint=" else "", e.constraint orelse "" });
    } else {
        std.log.err("[pg] {s} {s}: {s}{s}{s}", .{ e.code, @errorName(typed), e.message, if (e.constraint != null) " constraint=" else "", e.constraint orelse "" });
    }
    if (e.detail) |d| std.log.debug("[pg] detail: {s}", .{d});
    return typed;
}

// ── Prepared statement cache ────────────────────────────────────────────────

/// The name a statement gets on the server: its SQL text, hashed (128 bits,
/// so two queries of an app never share a name).
const StmtName = [33]u8;

fn stmtName(sql: []const u8) StmtName {
    var name: StmtName = undefined;
    name[0] = 's';
    const a = std.hash.Wyhash.hash(0, sql);
    const b = std.hash.Wyhash.hash(0x9e3779b97f4a7c15, sql);
    _ = std.fmt.bufPrint(name[1..], "{x:0>16}{x:0>16}", .{ a, b }) catch unreachable;
    return name;
}

/// The driver options of a query: a cache name when the cache is on and
/// the query has parameters (one without goes through the simple protocol).
/// Makes room first when the connection keeps `statement_cache` already.
/// Whether a statement may be kept prepared. Not one with an optional
/// filter or a switch on a parameter (`($1 = '' OR col = $1)`, `$2 = 0 OR`,
/// `$3 IS NULL OR`, `($4 = 'all' OR ...)`, `$5 = true OR`, `OR $1 IS NULL`,
/// `COALESCE($1, col)`, `NULLIF($1, '') IS NULL OR`, a boolean parameter
/// alone on one side of OR (`($2 OR NOT x)`, `(x OR $2::boolean)`),
/// `CASE WHEN $1 THEN ...`): after a few runs of a named
/// statement Postgres may switch to a generic plan, which cannot drop the
/// unused branch and so serves every combination of filters, often by
/// reading the whole table (measured: 293 ms against 2 ms for a page of a
/// 20 000-row list). Unnamed, as before the cache, the statement is
/// planned for its values on every run. `/* spider:no-cache */` anywhere
/// in the SQL keeps any other statement out of the cache.
fn cacheable(sql: []const u8) bool {
    if (std.mem.indexOf(u8, sql, "spider:no-cache") != null) return false;
    var i: usize = 0;
    while (std.mem.indexOfScalarPos(u8, sql, i, '$')) |at| {
        i = at + 1;
        var j = at + 1;
        while (j < sql.len and std.ascii.isDigit(sql[j])) j += 1;
        if (j == at + 1) continue;
        // `$N` after `OR` (`OR $1 IS NULL`), or inside `COALESCE(`.
        const before = std.mem.trimEnd(u8, sql[0..at], " \t\r\n(");
        if (endsWithWord(before, "or") and optionalTest(sql, skipCasts(sql, j)) != null) return false;
        if (endsWithWord(before, "coalesce")) return false;
        // `CASE WHEN $1 THEN a = $2 ELSE b = $2 END`: which filter runs.
        if (endsWithWord(before, "when") and caseSwitchesFilter(sql, skipCasts(sql, j))) return false;
        // `NULLIF($1, '') IS NULL OR`, `(NULLIF($2, '') IS NOT NULL AND ...)`.
        if (endsWithWord(before, "nullif")) {
            if (nullIfTested(sql, skipCasts(sql, j))) |end| {
                const outside = std.mem.trimEnd(u8, before[0 .. before.len - "nullif".len], " \t\r\n(");
                const next = sql[skipSpace(sql, end)..];
                if (startsWithWord(next, "or") or startsWithWord(next, "and") or endsWithWord(outside, "or")) return false;
            }
        }
        // A boolean parameter alone on one side of OR: `($2 OR NOT x)`,
        // `(x.active OR $2::boolean)`, `(NOT $1 OR x)`.
        const after = sql[skipSpace(sql, skipCasts(sql, j))..];
        const operand_start = endsWithWord(before, "and") or endsWithWord(before, "or") or
            endsWithWord(before, "where") or endsWithWord(before, "not");
        if (operand_start and startsWithWord(after, "or")) return false;
        if (endsWithWord(before, "or") and (after.len == 0 or after[0] == ')' or startsWithWord(after, "and") or startsWithWord(after, "or"))) return false;
        // `$N = '' OR`, `$N = 0 OR`, `$N IS NULL OR`.
        if (optionalTest(sql, skipCasts(sql, j))) |test_end| {
            if (startsWithWord(sql[skipSpace(sql, test_end)..], "or")) return false;
        }
    }
    return true;
}

/// After `$N`: past `::type`, `::type[]` and `::a::b` casts.
fn skipCasts(sql: []const u8, from: usize) usize {
    var j = from;
    while (j + 1 < sql.len and sql[j] == ':' and sql[j + 1] == ':') {
        j += 2;
        while (j < sql.len and (std.ascii.isAlphanumeric(sql[j]) or sql[j] == '_')) j += 1;
        while (j + 1 < sql.len and sql[j] == '[' and sql[j + 1] == ']') j += 2;
    }
    return j;
}

/// A comparison of the parameter with a fixed value at `from` (spaces
/// allowed): `= ''`, `= 'all'`, `= 0`, `= -1`, `= true`, `= false` (or with
/// `<>` / `!=`) or `IS NULL`. Where it ends, or null.
fn optionalTest(sql: []const u8, from: usize) ?usize {
    var j = skipSpace(sql, from);
    const op: usize = if (std.mem.startsWith(u8, sql[j..], "<>") or std.mem.startsWith(u8, sql[j..], "!="))
        2
    else if (j < sql.len and sql[j] == '=')
        1
    else
        0;
    if (op > 0) {
        j = skipSpace(sql, j + op);
        if (j < sql.len and sql[j] == '\'') {
            const end = std.mem.indexOfScalarPos(u8, sql, j + 1, '\'') orelse return null;
            return end + 1;
        }
        var k = j;
        if (k < sql.len and sql[k] == '-') k += 1;
        const digits = k;
        while (k < sql.len and std.ascii.isDigit(sql[k])) k += 1;
        if (k > digits and (k == sql.len or !(std.ascii.isAlphanumeric(sql[k]) or sql[k] == '_'))) return k;
        for ([_][]const u8{ "true", "false" }) |w| if (startsWithWord(sql[j..], w)) return j + w.len;
        return null;
    }
    if (!startsWithWord(sql[j..], "is")) return null;
    j = skipSpace(sql, j + 2);
    if (!startsWithWord(sql[j..], "null")) return null;
    return j + 4;
}

/// After `WHEN $N` at `from`: `THEN` and a comparison before the next
/// `WHEN`, `ELSE` or `END` (the CASE picks a filter, not a value). Only
/// outside parentheses, and not past a nested CASE (both are values).
fn caseSwitchesFilter(sql: []const u8, from: usize) bool {
    var j = skipSpace(sql, from);
    if (!startsWithWord(sql[j..], "then")) return false;
    j += 4;
    var depth: usize = 0;
    while (j < sql.len) : (j += 1) {
        const c = sql[j];
        if (c == '(') {
            depth += 1;
            continue;
        }
        if (c == ')') {
            if (depth == 0) return false;
            depth -= 1;
            continue;
        }
        if (depth > 0) continue;
        if (c == '=' or c == '<' or c == '>') return true;
        if (j > 0 and (std.ascii.isAlphanumeric(sql[j - 1]) or sql[j - 1] == '_')) continue;
        const rest = sql[j..];
        if (startsWithWord(rest, "when") or startsWithWord(rest, "else") or startsWithWord(rest, "end") or startsWithWord(rest, "case")) return false;
        if (startsWithWord(rest, "like") or startsWithWord(rest, "ilike") or startsWithWord(rest, "in")) return true;
    }
    return false;
}

/// After `NULLIF($N` at `from`: `, <literal>)`, casts, then `IS NULL` or
/// `IS NOT NULL`. Where that ends, or null.
fn nullIfTested(sql: []const u8, from: usize) ?usize {
    var j = skipSpace(sql, from);
    if (j >= sql.len or sql[j] != ',') return null;
    j = skipSpace(sql, j + 1);
    if (j < sql.len and sql[j] == '\'') {
        j = (std.mem.indexOfScalarPos(u8, sql, j + 1, '\'') orelse return null) + 1;
    } else {
        if (j < sql.len and sql[j] == '-') j += 1;
        const digits = j;
        while (j < sql.len and std.ascii.isDigit(sql[j])) j += 1;
        if (j == digits) return null;
    }
    j = skipSpace(sql, skipCasts(sql, j));
    if (j >= sql.len or sql[j] != ')') return null;
    j = skipSpace(sql, skipCasts(sql, j + 1));
    if (!startsWithWord(sql[j..], "is")) return null;
    j = skipSpace(sql, j + 2);
    if (startsWithWord(sql[j..], "not")) j = skipSpace(sql, j + 3);
    if (!startsWithWord(sql[j..], "null")) return null;
    return j + 4;
}

fn skipSpace(sql: []const u8, from: usize) usize {
    var j = from;
    while (j < sql.len and std.ascii.isWhitespace(sql[j])) j += 1;
    return j;
}

fn startsWithWord(text: []const u8, word: []const u8) bool {
    if (text.len < word.len or !std.ascii.eqlIgnoreCase(text[0..word.len], word)) return false;
    return text.len == word.len or !(std.ascii.isAlphanumeric(text[word.len]) or text[word.len] == '_');
}

fn endsWithWord(text: []const u8, word: []const u8) bool {
    if (text.len < word.len or !std.ascii.eqlIgnoreCase(text[text.len - word.len ..], word)) return false;
    const k = text.len - word.len;
    return k == 0 or !(std.ascii.isAlphanumeric(text[k - 1]) or text[k - 1] == '_');
}

test "statement cache: optional filters stay out of it (a generic plan would read everything)" {
    const no = [_][]const u8{
        "SELECT * FROM t WHERE ($1 = '' OR t.k = $1) ORDER BY id DESC LIMIT $2",
        "SELECT * FROM t WHERE ($1::bigint = 0 OR t.id < $1)",
        "SELECT * FROM t WHERE ($2::text IS NULL OR e.autor = $2)",
        "SELECT * FROM t WHERE ($4::bigint::int = 0 OR x > $4)",
        "SELECT * FROM t WHERE (t.k = $1 OR $1 IS NULL)",
        "SELECT * FROM t WHERE ($1::text[] IS NULL OR t.k = ANY($1))",
        "SELECT * FROM t WHERE t.situacao = COALESCE($1, 'vigente')",
        "SELECT * FROM t WHERE ( $3 = ''\n  OR t.g = $3 )",
        "SELECT * FROM t WHERE t.id = $1 /* spider:no-cache */",
        "SELECT * FROM t WHERE ($5 = 'all' OR state = $5)",
        "SELECT * FROM t WHERE (t.reporter_id = $1 OR $3 = true OR $5 = true)",
        "SELECT * FROM t WHERE ($2::bool = false OR t.active)",
        "SELECT * FROM t WHERE ($1 = -1 OR t.n = $1)",
        "SELECT * FROM t WHERE ($3::text != 'restricted' OR m.role = 'admin')",
        "SELECT * FROM t WHERE ($3 <> '' OR t.x)",
        // NULLIF($N, '') tested for null: the same switch, spelled another way.
        "SELECT * FROM r WHERE r.x < now() AND (NULLIF($1, '') IS NULL OR a.team_id = NULLIF($1, '')::uuid)",
        "SELECT u.id FROM users u WHERE ((NULLIF($2, '') IS NOT NULL AND u.keycloak_id = $2) OR u.id::text = NULLIF($3, ''))",
        "SELECT * FROM t WHERE t.k = $1 OR NULLIF($2::text, '')::uuid IS NULL",
        // A boolean parameter alone on one side of OR: "include the inactive ones".
        "SELECT * FROM v WHERE v.k = $1 AND ($2 OR NOT r.by_branch)",
        "SELECT * FROM c WHERE c.k = $1 AND (c.active OR $2::boolean)",
        "SELECT * FROM a WHERE a.k = $1 AND ($7::boolean OR (c.active AND NOT c.x))",
        "SELECT * FROM t WHERE (NOT $1 OR t.public)",
        // CASE WHEN on a parameter: which column the filter reads.
        "SELECT u.id FROM users u WHERE (CASE WHEN $1 THEN u.keycloak_id = $2 ELSE u.id::text = $2 END)",
    };
    for (no) |sql| {
        if (cacheable(sql)) {
            std.debug.print("should not be cached: {s}\n", .{sql});
            return error.TestUnexpectedResult;
        }
    }
    const yes = [_][]const u8{
        "SELECT * FROM t WHERE t.id = $1",
        "SELECT * FROM t WHERE t.id = ANY($1::bigint[]) ORDER BY id",
        "WITH param AS (SELECT $1::text, $2::bigint) SELECT * FROM t WHERE t.k = $1",
        "SELECT * FROM t WHERE t.k = $1 OR t.j = $2",
        "SELECT $1::text IS NULL AS vazio",
        "UPDATE t SET n = $1 WHERE id = $2 AND ($3 IS NOT NULL)",
        "SELECT * FROM t WHERE t.n = $10 OR t.m = 0",
        "SELECT * FROM t WHERE $1 <> '' AND t.k = $1",
        "SELECT * FROM t WHERE t.k = $1 AND t.flag = true OR t.j = 2",
        "SELECT bool_or($2::text IS NOT NULL AND x.status::text = $2) FROM x",
        // NULLIF($N, '') as a value, not tested for null.
        "UPDATE t SET folder_id = NULLIF($3, '')::uuid WHERE id = $1",
        "SELECT * FROM p WHERE p.k = $1 AND (p.recipient_sub = $2 OR p.co_recipient_user_id = NULLIF($3, '')::uuid)",
        "SELECT NULLIF($1, '') IS NULL AS vazio",
        // A parameter compared with something is not a boolean operand.
        "SELECT * FROM t WHERE t.a = $1 OR t.b = $2 AND t.c",
        "SELECT * FROM t WHERE t.on = $1::boolean OR t.k = $2",
        // CASE WHEN on a parameter that picks a value, not a filter.
        "INSERT INTO t (a, b) VALUES ($1, CASE WHEN $2 THEN now() ELSE NULL END)",
        "UPDATE t SET p = CASE WHEN $4 THEN '0'::uuid ELSE $5::uuid END WHERE id = $1",
        "UPDATE t SET s = CASE WHEN $2::text = 'done' THEN now() ELSE s END WHERE id = $1",
        "INSERT INTO t (e) VALUES (CASE WHEN $1 THEN (CASE WHEN $2::timestamptz > now() THEN $2 END) ELSE $3 END)",
    };
    for (yes) |sql| {
        if (!cacheable(sql)) {
            std.debug.print("should be cached: {s}\n", .{sql});
            return error.TestUnexpectedResult;
        }
    }
}

fn cacheOpts(conn: *pg_lib.Conn, sql: []const u8, name: *const StmtName, n_params: usize, column_names: bool) pg_lib.Conn.QueryOpts {
    if (statement_cache == 0 or n_params == 0 or !cacheable(sql)) return .{ .column_names = column_names };
    const kept = &conn._prepared_statements;
    if (!kept.contains(name) and kept.count() >= statement_cache) {
        // Any one: the hot statements are prepared again on their next run.
        var it = kept.keyIterator();
        if (it.next()) |key| {
            var victim: StmtName = undefined;
            if (key.len == victim.len) {
                @memcpy(&victim, key.*);
                conn.deallocate(&victim) catch {};
            }
        }
    }
    return .{ .column_names = column_names, .cache_name = name };
}

/// Whether a failed query can run again after its cached statement is
/// dropped: the server refused the statement itself (changed table,
/// statement gone, name taken) outside a transaction. The cache entry is
/// dropped either way, so the next run prepares it again.
fn retryStale(conn: *pg_lib.Conn, err: anyerror, name: *const StmtName, opts: pg_lib.Conn.QueryOpts) bool {
    if (err != error.PG or opts.cache_name == null) return false;
    const e = conn.err orelse return false;
    const changed = std.mem.eql(u8, e.code, "0A000") and std.mem.indexOf(u8, e.message, "cached plan") != null;
    const gone = std.mem.eql(u8, e.code, "26000");
    const taken = std.mem.eql(u8, e.code, "42P05");
    if (!changed and !gone and !taken) return false;
    if (gone) {
        if (conn._prepared_statements.fetchRemove(name)) |kv| {
            var arena = kv.value.arena;
            arena.deinit();
        }
    } else {
        // Drops ours and the server's; fails in an aborted transaction,
        // where the next run on an idle connection tries again.
        conn.deallocate(name) catch {};
    }
    return conn._state == .idle;
}

/// conn.queryOpts through the statement cache.
fn runQuery(conn: *pg_lib.Conn, sql: []const u8, params: anytype) !*pg_lib.Result {
    const name = stmtName(sql);
    const opts = cacheOpts(conn, sql, &name, params.len, true);
    return conn.queryOpts(sql, params, opts) catch |err| {
        if (!retryStale(conn, err, &name, opts)) return err;
        return conn.queryOpts(sql, params, opts);
    };
}

/// conn.execOpts through the statement cache.
fn runExec(conn: *pg_lib.Conn, sql: []const u8, params: anytype) !?i64 {
    const name = stmtName(sql);
    const opts = cacheOpts(conn, sql, &name, params.len, false);
    return conn.execOpts(sql, params, opts) catch |err| {
        if (!retryStale(conn, err, &name, opts)) return err;
        return conn.execOpts(sql, params, opts);
    };
}

// ── Decoding (every result column arrives in binary format) ─────────────────

const oid_bool = 16;
const oid_bytea = 17;
const oid_int8 = 20;
const oid_int2 = 21;
const oid_int4 = 23;
const oid_oid = 26;
const oid_float4 = 700;
const oid_float8 = 701;
const oid_date = 1082;
const oid_time = 1083;
const oid_timestamp = 1114;
const oid_timestamptz = 1184;
const oid_numeric = 1700;
const oid_uuid = 2950;
const oid_jsonb = 3802;
const pg_epoch_us: i64 = 946_684_800_000_000; // 2000-01-01 in unix microseconds

fn readInt(data: []const u8, oid: i32) ?i64 {
    return switch (oid) {
        oid_int2 => if (data.len >= 2) @as(i64, std.mem.readInt(i16, data[0..2], .big)) else null,
        oid_int4 => if (data.len >= 4) @as(i64, std.mem.readInt(i32, data[0..4], .big)) else null,
        oid_int8 => if (data.len >= 8) std.mem.readInt(i64, data[0..8], .big) else null,
        oid_oid => if (data.len >= 4) @as(i64, std.mem.readInt(u32, data[0..4], .big)) else null,
        else => null,
    };
}

fn formatTimestamp(arena: std.mem.Allocator, us_since_2000: i64, utc_suffix: bool) ![]const u8 {
    if (us_since_2000 == std.math.maxInt(i64)) return "infinity";
    if (us_since_2000 == std.math.minInt(i64)) return "-infinity";
    const unix_us: i128 = @as(i128, us_since_2000) + pg_epoch_us;
    const secs: i128 = @divFloor(unix_us, std.time.us_per_s);
    const frac_ms: u64 = @intCast(@divFloor(@mod(unix_us, std.time.us_per_s), 1000));
    // Floor division: a moment before 1970 is a negative day and a time of
    // day that still counts forward from midnight.
    const date = civilFromDays(@intCast(@divFloor(secs, std.time.s_per_day)));
    if (date.year < 1) return error.TypeMismatch; // BC: Postgres writes those another way
    const of_day: u64 = @intCast(@mod(secs, std.time.s_per_day));
    return std.fmt.allocPrint(arena, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}.{d:0>3}{s}", .{
        @as(u64, @intCast(date.year)), date.month, date.day, of_day / 3600, (of_day / 60) % 60, of_day % 60, frac_ms, if (utc_suffix) "Z" else "",
    });
}

fn formatDate(arena: std.mem.Allocator, days_since_2000: i32) ![]const u8 {
    const date = civilFromDays(@as(i64, days_since_2000) + 10957); // 1970-01-01 -> 2000-01-01
    if (date.year < 1) return error.TypeMismatch; // BC: Postgres writes those another way
    return std.fmt.allocPrint(arena, "{d:0>4}-{d:0>2}-{d:0>2}", .{ @as(u64, @intCast(date.year)), date.month, date.day });
}

const Civil = struct { year: i64, month: u8, day: u8 };

/// The calendar date of a day counted from 1970-01-01, before or after it
/// (proleptic Gregorian, as Postgres counts). std's epoch types only go
/// forward from 1970. The arithmetic is Howard Hinnant's civil_from_days.
fn civilFromDays(days_since_1970: i64) Civil {
    const z = days_since_1970 + 719468; // days since 0000-03-01
    const era = @divFloor(z, 146097); // 400-year cycles
    const day_of_era: u64 = @intCast(z - era * 146097); // 0..146096
    const year_of_era = (day_of_era - day_of_era / 1460 + day_of_era / 36524 - day_of_era / 146096) / 365; // 0..399
    const day_of_year = day_of_era - (365 * year_of_era + year_of_era / 4 - year_of_era / 100); // 0..365, from March 1
    const month_from_march = (5 * day_of_year + 2) / 153; // 0..11
    const day: u8 = @intCast(day_of_year - (153 * month_from_march + 2) / 5 + 1);
    const month: u8 = @intCast(if (month_from_march < 10) month_from_march + 3 else month_from_march - 9);
    const year = @as(i64, @intCast(year_of_era)) + era * 400;
    return .{ .year = if (month <= 2) year + 1 else year, .month = month, .day = day };
}

fn numericText(arena: std.mem.Allocator, data: []const u8) ![]const u8 {
    if (data.len < 8) return error.TypeMismatch;
    const n = pg_lib.types.Numeric.decodeKnown(data);
    const buf = try arena.alloc(u8, n.estimatedStringLen());
    return n.toString(buf);
}

/// Human-readable text for a binary column value.
fn textOf(arena: std.mem.Allocator, data: []const u8, oid: i32) ![]const u8 {
    return switch (oid) {
        oid_bool => if (data.len > 0 and data[0] != 0) "true" else "false",
        oid_int2, oid_int4, oid_int8, oid_oid => std.fmt.allocPrint(arena, "{d}", .{readInt(data, oid) orelse return error.TypeMismatch}),
        oid_float4, oid_float8 => std.fmt.allocPrint(arena, "{d}", .{readFloat(data, oid) orelse return error.TypeMismatch}),
        oid_numeric => numericText(arena, data),
        oid_uuid => blk: {
            if (data.len != 16) return error.TypeMismatch;
            const txt = try pg_lib.types.UUID.toString(data);
            break :blk arena.dupe(u8, &txt);
        },
        oid_timestamp => formatTimestamp(arena, std.mem.readInt(i64, data[0..8], .big), false),
        oid_timestamptz => formatTimestamp(arena, std.mem.readInt(i64, data[0..8], .big), true),
        oid_date => formatDate(arena, std.mem.readInt(i32, data[0..4], .big)),
        oid_time => blk: {
            const us = std.mem.readInt(i64, data[0..8], .big);
            const s_total = @divFloor(us, std.time.us_per_s);
            const secs: u64 = @intCast(@max(0, s_total));
            break :blk std.fmt.allocPrint(arena, "{d:0>2}:{d:0>2}:{d:0>2}", .{ secs / 3600, (secs / 60) % 60, secs % 60 });
        },
        // jsonb binary = 1 version byte + the JSON text.
        oid_jsonb => arena.dupe(u8, if (data.len > 0) data[1..] else data),
        // text, varchar, bpchar, name, json, enums, bytea (raw bytes)...: the
        // binary form IS the value.
        else => arena.dupe(u8, data),
    };
}

fn readFloat(data: []const u8, oid: i32) ?f64 {
    return switch (oid) {
        oid_float4 => if (data.len >= 4) @as(f64, @as(f32, @bitCast(std.mem.readInt(u32, data[0..4], .big)))) else null,
        oid_float8 => if (data.len >= 8) @as(f64, @bitCast(std.mem.readInt(u64, data[0..8], .big))) else null,
        else => null,
    };
}

/// "7", "+7", "-7.000" -> integer; any non-zero fraction is a TypeMismatch.
fn integralText(text: []const u8) !i128 {
    const t = std.mem.trim(u8, text, " ");
    const dot = std.mem.indexOfScalar(u8, t, '.');
    const int_part = if (dot) |d| t[0..d] else t;
    if (dot) |d| for (t[d + 1 ..]) |ch| if (ch != '0') return error.TypeMismatch;
    const digits = if (int_part.len > 0 and int_part[0] == '+') int_part[1..] else int_part;
    return std.fmt.parseInt(i128, digits, 10) catch error.TypeMismatch;
}

fn intFrom(comptime I: type, data: []const u8, oid: i32, arena: std.mem.Allocator) !I {
    const wide: i128 = if (readInt(data, oid)) |v| v else switch (oid) {
        // SUM()/AVG()/numeric columns: integral values only.
        oid_numeric => try integralText(try numericText(arena, data)),
        oid_bool, oid_float4, oid_float8, oid_uuid, oid_timestamp, oid_timestamptz, oid_date, oid_time, oid_jsonb, oid_bytea => return error.TypeMismatch,
        // text-like (e.g. a ::text cast of a number)
        else => std.fmt.parseInt(i128, std.mem.trim(u8, data, " "), 10) catch return error.TypeMismatch,
    };
    return std.math.cast(I, wide) orelse error.IntegerOverflow;
}

fn floatFrom(comptime F: type, data: []const u8, oid: i32, arena: std.mem.Allocator) !F {
    if (readFloat(data, oid)) |v| return @floatCast(v);
    if (readInt(data, oid)) |v| return @floatFromInt(v);
    return switch (oid) {
        oid_numeric => blk: {
            if (data.len < 8) return error.TypeMismatch;
            break :blk @floatCast(pg_lib.types.Numeric.decodeKnown(data).toFloat());
        },
        oid_bool, oid_uuid, oid_timestamp, oid_timestamptz, oid_date, oid_time, oid_jsonb, oid_bytea => error.TypeMismatch,
        else => @floatCast(std.fmt.parseFloat(f64, std.mem.trim(u8, try arena.dupe(u8, data), " ")) catch return error.TypeMismatch),
    };
}

fn decodeField(comptime T: type, data: []const u8, oid: i32, arena: std.mem.Allocator) !T {
    const info = @typeInfo(T);
    if (info == .optional) {
        return try decodeField(info.optional.child, data, oid, arena);
    }
    if (info == .@"enum") {
        // enum columns arrive as their label; also accept a text cast
        return std.meta.stringToEnum(T, data) orelse error.InvalidEnumValue;
    }
    if (comptime isArrayField(T)) return decodeArray(info.pointer.child, data, arena);
    return switch (T) {
        []const u8 => try textOf(arena, data, oid),
        bool => switch (oid) {
            oid_bool => data.len > 0 and data[0] != 0,
            oid_int2, oid_int4, oid_int8 => (readInt(data, oid) orelse return error.TypeMismatch) != 0,
            else => if (std.mem.eql(u8, data, "t") or std.mem.eql(u8, data, "true") or std.mem.eql(u8, data, "1"))
                true
            else if (std.mem.eql(u8, data, "f") or std.mem.eql(u8, data, "false") or std.mem.eql(u8, data, "0"))
                false
            else
                error.TypeMismatch,
        },
        i8, i16, i32, i64, u8, u16, u32, u64 => try intFrom(T, data, oid, arena),
        f32, f64 => try floatFrom(T, data, oid, arena),
        else => @compileError("decodeField: unsupported field type " ++ @typeName(T)),
    };
}

/// A slice field other than text: it takes an array column.
fn isArrayField(comptime T: type) bool {
    const info = @typeInfo(T);
    return T != []const u8 and info == .pointer and info.pointer.size == .slice;
}

/// An array column (TEXT[], INT4[], ...) as a slice of `Elem`, allocated in
/// `arena`. Postgres sends: how many dimensions, a flag, the element type,
/// then for each dimension its length and lower bound, then each element
/// as a length (-1 for NULL) and its bytes. One dimension only: an array of
/// arrays is error.TypeMismatch, and so is a column that is not an array.
fn decodeArray(comptime Elem: type, data: []const u8, arena: std.mem.Allocator) ![]const Elem {
    if (data.len < 12) return error.TypeMismatch;
    const dimensions = std.mem.readInt(i32, data[0..4], .big);
    const element_oid = std.mem.readInt(i32, data[8..12], .big);
    if (dimensions == 0) return &.{};
    if (dimensions != 1 or data.len < 20) return error.TypeMismatch;
    const count = std.mem.readInt(i32, data[12..16], .big);
    if (count < 0) return error.TypeMismatch;

    const out = try arena.alloc(Elem, @intCast(count));
    var at: usize = 20;
    for (out) |*item| {
        if (data.len < at + 4) return error.TypeMismatch;
        const len = std.mem.readInt(i32, data[at..][0..4], .big);
        at += 4;
        if (len < 0) {
            if (@typeInfo(Elem) != .optional) return error.UnexpectedNull;
            item.* = null;
            continue;
        }
        const size: usize = @intCast(len);
        if (data.len < at + size) return error.TypeMismatch;
        item.* = try decodeField(Elem, data[at..][0..size], element_oid, arena);
        at += size;
    }
    return out;
}

fn zeroValue(comptime T: type) T {
    const info = @typeInfo(T);
    if (info == .optional) return null;
    if (comptime isArrayField(T)) return &.{};
    if (info == .@"enum") return @fromBackingInt(@intCast(0));
    return switch (T) {
        []const u8 => "",
        bool => false,
        i8, i16, i32, i64, u8, u16, u32, u64 => 0,
        f32, f64 => 0.0,
        else => @compileError("zeroValue: unsupported field type " ++ @typeName(T)),
    };
}

fn sqlHead(sql: []const u8) []const u8 {
    const t = std.mem.trim(u8, sql, " \t\r\n");
    return t[0..@min(t.len, 80)];
}

/// One flag per struct field: `.warn` logs a field's issue once per process
/// (a query in a timer or a hot page would otherwise repeat the same line on
/// every call). Holds no code, only the variable.
fn WarnedOnce(comptime T: type, comptime field: []const u8) type {
    return struct {
        comptime {
            _ = T;
            _ = field;
        }
        var flag = std.atomic.Value(bool).init(false);
    };
}

/// Logs a mapping issue; returns the error under `.fail`, nothing under
/// `.warn` (the caller then uses the zero value).
noinline fn reportMappingIssue(err: MappingError, type_name: []const u8, field: []const u8, sql: []const u8, warned: *std.atomic.Value(bool)) MappingError!void {
    switch (mapping_mode) {
        .fail => {
            std.log.err("[pg] {s} mapping {s}.{s} for \"{s}\"", .{ @errorName(err), type_name, field, sqlHead(sql) });
            return err;
        },
        .warn => {
            if (!warned.swap(true, .monotonic)) {
                std.log.warn("[pg] {s} mapping {s}.{s} for \"{s}\" (DbConfig.mapping = .warn: using the zero value; logged once)", .{ @errorName(err), type_name, field, sqlHead(sql) });
            }
        },
    }
}

/// A column that did not decode into its field (not generic, see mappingIssue).
noinline fn reportDecodeIssue(err: anyerror, type_name: []const u8, field: []const u8, oid: i32, sql: []const u8) void {
    std.log.err("[pg] {s} decoding {s}.{s} (column oid {d}) for \"{s}\"", .{ @errorName(err), type_name, field, oid, sqlHead(sql) });
}

/// The index of the column named `name`, if the result has one.
fn columnIndex(result: *pg_lib.Result, name: []const u8) ?usize {
    for (result.column_names, 0..) |col, i| {
        if (std.mem.eql(u8, col, name)) return i;
    }
    return null;
}

fn mapRow(comptime T: type, result: *pg_lib.Result, row: pg_lib.Row, arena: std.mem.Allocator, sql: []const u8) !T {
    var item: T = undefined;
    const info = @typeInfo(T).@"struct";
    // Per field, one call to code generic only on the field's type (and its
    // default): a struct does not get its own copy of the decoding and
    // reporting, which kept Debug binaries hundreds of MB bigger.
    inline for (info.field_names, info.field_types, info.field_attrs) |field_name, field_type, attrs| {
        @field(item, field_name) = try mapField(
            field_type,
            comptime attrs.defaultValue(field_type),
            result,
            row,
            arena,
            sql,
            @typeName(T),
            field_name,
            &WarnedOnce(T, field_name).flag,
        );
    }
    return item;
}

/// The value of one field: its column decoded, or null / the default / the
/// mapping rule when the column is missing or NULL.
fn mapField(
    comptime FieldT: type,
    comptime default: ?FieldT,
    result: *pg_lib.Result,
    row: pg_lib.Row,
    arena: std.mem.Allocator,
    sql: []const u8,
    type_name: []const u8,
    field: []const u8,
    warned: *std.atomic.Value(bool),
) !FieldT {
    const is_optional = @typeInfo(FieldT) == .optional;
    const ci = columnIndex(result, field) orelse {
        if (is_optional) return null;
        if (default) |d| return d;
        try reportMappingIssue(error.ColumnMissing, type_name, field, sql, warned);
        return zeroValue(FieldT);
    };
    const value = row.values[ci];
    if (value.is_null) {
        if (is_optional) return null;
        if (default) |d| return d;
        try reportMappingIssue(error.UnexpectedNull, type_name, field, sql, warned);
        return zeroValue(FieldT);
    }
    return decodeField(FieldT, value.data, row.oids[ci], arena) catch |err| {
        const e: anyerror = err;
        if (e != error.TypeMismatch and e != error.IntegerOverflow and e != error.InvalidEnumValue) return err;
        reportDecodeIssue(err, type_name, field, row.oids[ci], sql);
        if (mapping_mode == .warn) return zeroValue(FieldT);
        return err;
    };
}

/// Scalar results (query(i32/i64, ...)): first column of the first row.
fn scalar(comptime T: type, row: pg_lib.Row, arena: std.mem.Allocator) !?T {
    const v = row.values[0];
    if (v.is_null) return null;
    return try decodeField(T, v.data, row.oids[0], arena);
}

fn execTyped(
    conn: *pg_lib.Conn,
    comptime T: type,
    arena: std.mem.Allocator,
    sql: []const u8,
    params: anytype,
) !QueryResult(T) {
    if (T == void) {
        _ = runExec(conn, sql, params) catch |err| return fail(conn, err);
        return {};
    }

    var result = runQuery(conn, sql, params) catch |err| return fail(conn, err);
    defer result.deinit();

    if (T == i32 or T == i64) {
        const row = (result.next() catch |err| return fail(conn, err)) orelse return 0;
        const v = (try scalar(T, row, arena)) orelse 0;
        while (result.next() catch |err| return fail(conn, err)) |_| {}
        return v;
    }

    var items = std.ArrayListUnmanaged(T).empty;
    // Errors can also arrive mid-stream (e.g. division by zero on row N).
    while (result.next() catch |err| return fail(conn, err)) |row| {
        try items.append(arena, try mapRow(T, result, row, arena, sql));
    }
    return try items.toOwnedSlice(arena);
}

fn execTypedOne(
    conn: *pg_lib.Conn,
    comptime T: type,
    arena: std.mem.Allocator,
    sql: []const u8,
    params: anytype,
) !?T {
    var result = runQuery(conn, sql, params) catch |err| return fail(conn, err);
    defer result.deinit();

    const row = (result.next() catch |err| return fail(conn, err)) orelse return null;

    const out: ?T = if (T == i32 or T == i64)
        try scalar(T, row, arena)
    else
        try mapRow(T, result, row, arena, sql);

    // Drain remaining CommandComplete + ReadyForQuery messages so conn._state
    // is restored to .idle/.transaction before the connection is reused.
    // Without this, transactions fail with ConnectionBusy on the next operation.
    while (result.next() catch |err| return fail(conn, err)) |_| {}

    return out;
}

/// Runs one statement with `$1`, `$2`... parameters on a connection of the
/// pool and gives back what `T` asks for:
/// - a struct: every row as a `[]T` allocated in `arena`. A field takes the
///   column of the same name. Fields may be `[]const u8`, `bool`, integers
///   (`i8` to `i64`, `u8` to `u64`), `f32`, `f64`, enums (the label of a
///   Postgres enum or a text), optionals of those, and slices of those for
///   an array column: `tags: []const []const u8` takes a `TEXT[]`,
///   `ids: []const i64` a `BIGINT[]` (one dimension; a NULL element needs
///   an optional element type). A `[]const u8` field
///   accepts any column: bool, integers, floats, numeric, uuid, date, time
///   ("07:05:09", fractions dropped), timestamp and jsonb come as text
///   ("2026-09-26T18:40:33.183Z" for a timestamptz, in UTC); any other
///   type comes as the bytes Postgres sent, which is the text itself for
///   text, varchar, json and enums.
/// - `i32` or `i64`: the first column of the first row; 0 when there is no
///   row or the value is NULL.
/// - `void`: nothing; for INSERT, UPDATE and DELETE.
///
/// Fails with:
/// - a `DbError` when Postgres refuses the statement (`lastError()` has the
///   details), e.g. error.UniqueViolation;
/// - a `MappingError` when a row does not fit `T`: error.ColumnMissing and
///   error.UnexpectedNull (a field that is neither optional nor has a
///   default; see `DbConfig.mapping`), error.TypeMismatch,
///   error.IntegerOverflow; error.InvalidEnumValue for an unknown enum label;
/// - error.UseBeginForTransactions for BEGIN, COMMIT, ROLLBACK or SAVEPOINT:
///   each call may run on a different connection. Use `begin()`.
///
/// ```zig
/// const posts = try spider.pg.query(Post, c.arena, "SELECT id, title FROM posts WHERE author_id = $1", .{author_id});
/// const total = try spider.pg.query(i64, c.arena, "SELECT count(*) FROM posts", .{});
/// try spider.pg.query(void, c.arena, "DELETE FROM posts WHERE id = $1", .{id});
/// ```
pub fn query(
    comptime T: type,
    arena: std.mem.Allocator,
    sql: []const u8,
    params: anytype,
) !QueryResult(T) {
    try guardSingle(sql);
    const conn = try db_pool.?.acquire();
    defer db_pool.?.release(conn);
    return execTyped(conn, T, arena, sql, params);
}

/// The first row of a statement, or null when it returns no row. `T` is a
/// struct, mapped as in `query`, or `i32`/`i64` for the first column (null
/// when that value is NULL). Further rows are discarded. Fails as `query`.
///
/// ```zig
/// const post = try spider.pg.queryOne(Post, c.arena, "SELECT id, title FROM posts WHERE id = $1", .{id}) orelse return error.NotFound;
/// ```
pub fn queryOne(
    comptime T: type,
    arena: std.mem.Allocator,
    sql: []const u8,
    params: anytype,
) !?T {
    try guardSingle(sql);
    const conn = try db_pool.?.acquire();
    defer db_pool.?.release(conn);
    return execTypedOne(conn, T, arena, sql, params);
}

/// Execute raw SQL without parameters. Supports multiple statements separated by ';'.
///
/// With `void` as `T` the script (DDL, migrations) runs statement by
/// statement on one connection and stops at the first that fails; the ones
/// before it stay applied unless the script has its own `BEGIN; ...;
/// COMMIT`, which is allowed here when balanced: a failure inside it rolls
/// the transaction back. A `;` inside a string, a
/// comment or a `$$ ... $$` body does not split. With another `T` it is
/// `query` for one statement without parameters.
///
/// ```zig
/// try spider.pg.queryExecute(void, arena, "CREATE TABLE IF NOT EXISTS posts (id serial PRIMARY KEY, title text NOT NULL)");
/// ```
pub fn queryExecute(
    comptime T: type,
    arena: std.mem.Allocator,
    sql: []const u8,
) !QueryResult(T) {
    if (T == void) try guardMulti(sql) else try guardSingle(sql);
    const conn = try db_pool.?.acquire();
    defer db_pool.?.release(conn);

    if (T == void) return runScript(conn, sql);

    return execTyped(conn, T, arena, sql, .{});
}

/// Runs a script statement by statement on `conn`. When a statement fails
/// inside a transaction the script opened itself (`BEGIN; ...; COMMIT`),
/// that transaction is rolled back before the error is returned: the
/// connection used to go back to the pool mid-transaction, where it was
/// closed and opened again.
fn runScript(conn: *pg_lib.Conn, sql: []const u8) !void {
    var in_transaction = false;
    var it: Statements = .{ .sql = sql };
    while (it.next()) |stmt| {
        _ = conn.exec(stmt, .{}) catch |err| {
            const failure = fail(conn, err);
            if (in_transaction) conn.rollback() catch {};
            return failure;
        };
        switch (txControl(stmt)) {
            .open => in_transaction = true,
            .close => in_transaction = false,
            .none, .inside => {},
        }
    }
}

/// The first row of one statement without parameters:
/// `queryOne(T, arena, sql, .{})`.
pub fn queryOneExecute(
    comptime T: type,
    arena: std.mem.Allocator,
    sql: []const u8,
) !?T {
    try guardSingle(sql);
    const conn = try db_pool.?.acquire();
    defer db_pool.?.release(conn);
    return execTypedOne(conn, T, arena, sql, .{});
}

/// Starts a transaction: takes a connection from the pool, sends BEGIN and
/// keeps the connection for the `Transaction` until `commit()` or
/// `rollback()`. Always `defer tx.rollback()`: it does nothing after a
/// commit and returns the connection in every other case.
///
/// ```zig
/// var tx = try spider.pg.begin();
/// defer tx.rollback();
/// try tx.query(void, c.arena, "INSERT INTO users (name) VALUES ($1)", .{name});
/// try tx.commit();
/// ```
pub fn begin() !Transaction {
    const conn = try db_pool.?.acquire();
    _ = conn.exec("BEGIN", .{}) catch |err| {
        const typed = fail(conn, err);
        db_pool.?.release(conn);
        return typed;
    };
    return Transaction{ .conn = conn };
}

/// Runs `body(&tx, context)` inside one transaction on one pinned connection:
/// commits when it returns normally, rolls back when it returns an error (the
/// error is passed through). Returns what `body` returned; when the COMMIT
/// itself fails, the transaction is rolled back and that error is returned.
///
/// ```zig
/// const NewPost = struct { arena: std.mem.Allocator, title: []const u8 };
/// const input: NewPost = .{ .arena = c.arena, .title = title };
/// const id = try spider.pg.transaction(i64, input, struct {
///     fn run(tx: *spider.pg.Transaction, in: NewPost) !i64 {
///         const sql = "INSERT INTO posts (title) VALUES ($1) RETURNING id";
///         return tx.query(i64, in.arena, sql, .{in.title});
///     }
/// }.run);
/// ```
pub fn transaction(
    comptime R: type,
    context: anytype,
    comptime body: fn (*Transaction, @TypeOf(context)) anyerror!R,
) !R {
    var tx = try begin();
    errdefer tx.rollback();
    const result = try body(&tx, context);
    try tx.commit();
    return result;
}

// ── Transaction-control guard ───────────────────────────────────────────────

// internal: what txControl() tells the guards about a statement.
pub const TxControl = enum {
    none,
    /// BEGIN / START TRANSACTION
    open,
    /// COMMIT / END / ROLLBACK / ABORT
    close,
    /// SAVEPOINT / RELEASE / ROLLBACK TO — only meaningful inside a transaction
    inside,
};

// internal: `sql` past leading spaces and comments ("" when it holds
// nothing else: migrations.zig skips such a statement).
pub fn skipSqlNoise(sql: []const u8) []const u8 {
    var rest = sql;
    while (true) {
        rest = std.mem.trimStart(u8, rest, " \t\r\n");
        if (std.mem.startsWith(u8, rest, "--")) {
            const nl = std.mem.indexOfScalar(u8, rest, '\n') orelse return "";
            rest = rest[nl + 1 ..];
        } else if (std.mem.startsWith(u8, rest, "/*")) {
            const end = std.mem.indexOf(u8, rest, "*/") orelse return "";
            rest = rest[end + 2 ..];
        } else return rest;
    }
}

// internal: the first word of `sql` after spaces and comments, and what
// follows it (migrations.zig reads the leading keywords of a statement).
pub fn nextWord(sql: []const u8) struct { word: []const u8, rest: []const u8 } {
    const s = skipSqlNoise(sql);
    var i: usize = 0;
    while (i < s.len and std.ascii.isAlphabetic(s[i])) i += 1;
    return .{ .word = s[0..i], .rest = s[i..] };
}

// internal: classifies the leading keyword(s) of one SQL statement.
pub fn txControl(sql: []const u8) TxControl {
    const first = nextWord(sql);
    const w = first.word;
    const second = nextWord(first.rest).word;
    const eq = std.ascii.eqlIgnoreCase;
    if (eq(w, "BEGIN")) return .open;
    if (eq(w, "START")) return if (eq(second, "TRANSACTION")) .open else .none;
    if (eq(w, "COMMIT") or eq(w, "ROLLBACK")) {
        if (eq(second, "PREPARED")) return .none; // two-phase commit, valid outside a tx
        if (eq(second, "TO")) return .inside;
        return .close;
    }
    if (eq(w, "END") or eq(w, "ABORT")) return .close;
    if (eq(w, "SAVEPOINT") or eq(w, "RELEASE")) return .inside;
    return .none;
}

// internal: the statements of a script, one at a time, trimmed, empty ones
// skipped (execRaw, and migrations.zig for a module's migration). A `;`
// only ends a statement outside strings ('..'), quoted names (".."),
// dollar-quoted bodies ($$..$$, $tag$..$tag$) and comments (-- and /* */):
// a function body such as `$$ BEGIN ...; END; $$` stays in one piece.
pub const Statements = struct {
    sql: []const u8,
    pos: usize = 0,

    // internal: the next statement, trimmed, or null at the end.
    pub fn next(self: *Statements) ?[]const u8 {
        while (self.pos < self.sql.len) {
            const start = self.pos;
            const end = self.endOfStatement();
            self.pos = @min(end + 1, self.sql.len);
            const stmt = std.mem.trim(u8, self.sql[start..end], " \n\r\t");
            if (stmt.len > 0) return stmt;
        }
        return null;
    }

    /// The index of the `;` that ends the statement at `pos`, or sql.len.
    fn endOfStatement(self: *Statements) usize {
        const sql = self.sql;
        var i = self.pos;
        while (i < sql.len) {
            const ch = sql[i];
            if (ch == ';') return i;
            if (ch == '\'' or ch == '"') {
                i = skipQuoted(sql, i, ch);
            } else if (ch == '-' and i + 1 < sql.len and sql[i + 1] == '-') {
                i = std.mem.indexOfScalarPos(u8, sql, i, '\n') orelse sql.len;
            } else if (ch == '/' and i + 1 < sql.len and sql[i + 1] == '*') {
                i = if (std.mem.indexOfPos(u8, sql, i + 2, "*/")) |close| close + 2 else sql.len;
            } else if (ch == '$') {
                i = skipDollarQuoted(sql, i);
            } else {
                i += 1;
            }
        }
        return sql.len;
    }

    /// Past the closing quote of the string or name opened at `open`. A
    /// doubled quote inside it is the quote character itself.
    fn skipQuoted(sql: []const u8, open: usize, quote: u8) usize {
        var i = open + 1;
        while (i < sql.len) : (i += 1) {
            if (sql[i] != quote) continue;
            if (i + 1 < sql.len and sql[i + 1] == quote) {
                i += 1;
                continue;
            }
            return i + 1;
        }
        return sql.len;
    }

    /// Past the closing tag of the `$tag$` body opened at `open`; one past
    /// the `$` when it does not open one (`$1`, a `$` inside a name).
    fn skipDollarQuoted(sql: []const u8, open: usize) usize {
        var tag_end = open + 1;
        while (tag_end < sql.len and (std.ascii.isAlphanumeric(sql[tag_end]) or sql[tag_end] == '_')) tag_end += 1;
        if (tag_end >= sql.len or sql[tag_end] != '$') return open + 1;
        // `$1$`-like tags do not exist: a tag does not start with a digit.
        if (tag_end > open + 1 and std.ascii.isDigit(sql[open + 1])) return open + 1;
        const tag = sql[open .. tag_end + 1];
        const close = std.mem.indexOfPos(u8, sql, tag_end + 1, tag) orelse return sql.len;
        return close + tag.len;
    }
};

test "Statements: a function body, strings and comments keep their semicolons" {
    const script =
        \\CREATE TABLE notes (id int, name text DEFAULT 'a; b');
        \\-- a comment; with a semicolon
        \\CREATE OR REPLACE FUNCTION set_updated_at()
        \\RETURNS TRIGGER AS $$
        \\BEGIN
        \\    NEW.updated_at = NOW();
        \\    RETURN NEW;
        \\END;
        \\$$ LANGUAGE plpgsql;
        \\/* block; comment */ CREATE TRIGGER t BEFORE UPDATE ON notes
        \\FOR EACH ROW EXECUTE FUNCTION set_updated_at();
        \\DO $body$ BEGIN PERFORM 1; END $body$;
        \\INSERT INTO notes VALUES ($1, 'it''s; fine') ;
        \\;
    ;
    var it: Statements = .{ .sql = script };
    try std.testing.expect(std.mem.startsWith(u8, it.next().?, "CREATE TABLE notes"));
    const function = it.next().?;
    try std.testing.expect(std.mem.indexOf(u8, function, "-- a comment; with a semicolon") != null);
    try std.testing.expect(std.mem.endsWith(u8, function, "$$ LANGUAGE plpgsql"));
    try std.testing.expect(std.mem.endsWith(u8, it.next().?, "EXECUTE FUNCTION set_updated_at()"));
    try std.testing.expectEqualStrings("DO $body$ BEGIN PERFORM 1; END $body$", it.next().?);
    try std.testing.expectEqualStrings("INSERT INTO notes VALUES ($1, 'it''s; fine')", it.next().?);
    try std.testing.expect(it.next() == null);
}

test "guardMulti: BEGIN and END inside a function body are not transaction control" {
    try guardMulti(
        \\CREATE OR REPLACE FUNCTION f() RETURNS TRIGGER AS $$
        \\BEGIN
        \\    RETURN NEW;
        \\END;
        \\$$ LANGUAGE plpgsql;
        \\CREATE TABLE t (id int);
    );
    try guardMulti("BEGIN; INSERT INTO t VALUES (1); COMMIT");
}

fn refuseTxControl(sql: []const u8) error{UseBeginForTransactions} {
    std.log.err(
        "[pg] refused \"{s}\": every pg.* call runs on its own pooled connection, so transaction " ++
            "control there can't wrap other statements. Use pg.begin() / pg.transaction() instead.",
        .{std.mem.trim(u8, sql, " \t\r\n;")},
    );
    return error.UseBeginForTransactions;
}

/// Single-statement entry points never accept transaction control.
fn guardSingle(sql: []const u8) error{UseBeginForTransactions}!void {
    if (txControl(sql) != .none) return refuseTxControl(sql);
}

/// Multi-statement entry points run everything on one connection, so a
/// BEGIN ... COMMIT/ROLLBACK pair inside the same call is a real transaction.
/// Unbalanced control would hand an in-transaction connection back to the pool.
fn guardMulti(sql: []const u8) error{UseBeginForTransactions}!void {
    var open = false;
    var it: Statements = .{ .sql = sql };
    while (it.next()) |stmt| {
        switch (txControl(stmt)) {
            .none => {},
            .open => {
                if (open) return refuseTxControl(sql);
                open = true;
            },
            .close => {
                if (!open) return refuseTxControl(sql);
                open = false;
            },
            .inside => if (!open) return refuseTxControl(sql),
        }
    }
    if (open) return refuseTxControl(sql);
}

/// Database transaction on ONE pinned connection. Use begin() (or
/// transaction()) to create one.
///
/// ```zig
/// var tx = try pg.begin();
/// defer tx.rollback();
/// try tx.query(void, arena, "INSERT INTO users (name) VALUES ($1)", .{"Alice"});
/// try tx.commit();
/// ```
///
/// After Postgres refuses a statement it aborts the transaction: further
/// statements (and commit) return error.TransactionAborted until rollback().
pub const Transaction = struct {
    /// The connection the transaction is pinned to. Set by `begin()`.
    conn: *pg_lib.Conn,
    /// True once `commit()` succeeded.
    committed: bool = false,
    /// True once `rollback()` ran.
    rolled_back: bool = false,

    fn check(self: *Transaction) !void {
        if (self.committed or self.rolled_back) return error.TransactionAlreadyFinished;
        if (self.conn._state == .fail) return error.TransactionAborted;
    }

    /// Deprecated: use tx.query(void, arena, sql, params) instead.
    pub fn exec(self: *Transaction, sql: []const u8, params: anytype) !void {
        try self.check();
        _ = runExec(self.conn, sql, params) catch |err| return fail(self.conn, err);
    }

    /// The module's `query`, on the transaction's connection. Also fails
    /// with error.TransactionAborted after a statement of this transaction
    /// failed, and with error.TransactionAlreadyFinished after `commit()`
    /// or `rollback()`.
    pub fn query(
        self: *Transaction,
        comptime T: type,
        arena: std.mem.Allocator,
        sql: []const u8,
        params: anytype,
    ) !QueryResult(T) {
        try self.check();
        return execTyped(self.conn, T, arena, sql, params);
    }

    /// The module's `queryOne`, on the transaction's connection. Fails as
    /// `Transaction.query`.
    pub fn queryOne(
        self: *Transaction,
        comptime T: type,
        arena: std.mem.Allocator,
        sql: []const u8,
        params: anytype,
    ) !?T {
        try self.check();
        return execTypedOne(self.conn, T, arena, sql, params);
    }

    /// Sends COMMIT and returns the connection to the pool. Fails with
    /// error.TransactionAborted when a statement failed before, and with
    /// error.TransactionAlreadyFinished on a second call.
    ///
    /// On failure the transaction stays open; the usual `defer tx.rollback()`
    /// then cleans it up and returns the connection.
    pub fn commit(self: *Transaction) !void {
        try self.check();
        _ = self.conn.exec("COMMIT", .{}) catch |err| return fail(self.conn, err);
        db_pool.?.release(self.conn);
        self.committed = true;
    }

    /// Undoes the transaction and returns the connection to the pool. Does
    /// nothing after `commit()` or a first `rollback()`.
    ///
    /// Safe to call at any point (also from `defer`), including after a
    /// failed statement: it uses the driver's rollback, which works on an
    /// aborted transaction, so the connection goes back to the pool clean
    /// instead of being torn down and reopened.
    pub fn rollback(self: *Transaction) void {
        if (self.committed or self.rolled_back) return;
        self.conn.rollback() catch {};
        db_pool.?.release(self.conn);
        self.rolled_back = true;
    }
};

// ── PgDriver (Database interface for ORM-style usage) ───────────────────────

fn pgExecFn(ptr: *anyopaque, sql: []const u8) anyerror!void {
    try guardMulti(sql);
    _ = ptr;
    const conn = try db_pool.?.acquire();
    defer db_pool.?.release(conn);
    return runScript(conn, sql);
}

fn pgDeinitFn(_: *anyopaque) void {}

// internal: adapter to the old generic `spider.Database` handle; apps call
// the functions above.
pub const PgDriver = struct {
    _dummy: u8 = 0,

    // internal: see PgDriver.
    pub fn database(_: *PgDriver) @import("spider").Database {
        return .{
            .ptr = @constCast(db_pool orelse @panic("PostgreSQL not initialized")),
            .exec_fn = pgExecFn,
            .deinit_fn = pgDeinitFn,
        };
    }
};

// ── Deprecated API ──────────────────────────────────────────────────────────

/// Deprecated: use query(void, arena, sql, params) instead.
pub fn exec(sql: []const u8, params: anytype) !void {
    try guardSingle(sql);
    const conn = try db_pool.?.acquire();
    defer db_pool.?.release(conn);
    _ = runExec(conn, sql, params) catch |err| return fail(conn, err);
}

/// Deprecated: use queryExecute(void, arena, sql) instead.
pub fn execRaw(sql: []const u8) !void {
    try guardMulti(sql);
    const conn = try db_pool.?.acquire();
    defer db_pool.?.release(conn);
    return runScript(conn, sql);
}

/// Deprecated: use query(T, arena, sql, params) instead.
pub fn queryWith(sql: []const u8, params: anytype) !Result {
    try guardSingle(sql);
    const conn = try db_pool.?.acquire();
    defer db_pool.?.release(conn);

    var pg_result = runQuery(conn, sql, params) catch |err| return fail(conn, err);
    defer pg_result.deinit();

    return collectResult(pg_result, std.heap.ArenaAllocator.init(db_allocator.?)) catch |err| return fail(conn, err);
}

/// Deprecated: use query(T, arena, sql, params) instead.
pub fn queryRaw(sql: []const u8, params: anytype) !Result {
    return queryWith(sql, params);
}

/// Deprecated: use query(T, arena, sql, params) instead.
pub fn queryRow(sql: []const u8, params: anytype) !Result {
    return queryWith(sql, params);
}

/// Deprecated: use query(T, arena, sql, params) instead.
pub fn queryAs(
    comptime T: type,
    allocator: std.mem.Allocator,
    sql: []const u8,
    params: anytype,
) !MappedRows(T) {
    try guardSingle(sql);
    const conn = try db_pool.?.acquire();
    defer db_pool.?.release(conn);

    var pg_result = runQuery(conn, sql, params) catch |err| return fail(conn, err);
    defer pg_result.deinit();

    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const aa = arena.allocator();

    var items = std.ArrayListUnmanaged(T).empty;
    while (pg_result.next() catch |err| return fail(conn, err)) |row| {
        try items.append(aa, try row.to(T, .{ .map = .name, .dupe = true, .allocator = aa }));
    }

    return MappedRows(T){
        .arena = arena,
        .items = try items.toOwnedSlice(aa),
    };
}

/// Deprecated: use queryOne(T, arena, sql, params) instead.
pub fn queryOneAs(
    comptime T: type,
    allocator: std.mem.Allocator,
    sql: []const u8,
    params: anytype,
) !?MappedRows(T) {
    var result = try queryAs(T, allocator, sql, params);
    if (result.items.len == 0) {
        result.deinit();
        return null;
    }
    return result;
}

// internal: what the deprecated queryAs() and queryOneAs() return.
pub fn MappedRows(comptime T: type) type {
    return struct {
        arena: std.heap.ArenaAllocator,
        items: []T,

        const Self = @This();

        // internal: frees the rows.
        pub fn deinit(self: *Self) void {
            self.arena.deinit();
        }
    };
}

// ── Deprecated Result type ──────────────────────────────────────────────────

/// Deprecated: use `query(T, arena, sql, params)`, which returns typed rows.
/// The untyped result of `queryWith`, `queryRaw` and `queryRow`: every value
/// as text, with NULL and the empty string both read as "".
pub const Result = struct {
    _arena: std.heap.ArenaAllocator,
    _col_names: [][]const u8,
    _values: [][]const u8,
    _row_count: usize,
    _col_count: usize,

    /// Deprecated: use `query` (see `Result`). Frees the result.
    pub fn deinit(self: *Result) void {
        self._arena.deinit();
    }

    /// Deprecated: use `query` (see `Result`). Number of rows.
    pub fn rows(self: *const Result) usize {
        return self._row_count;
    }

    /// Deprecated: use `query` (see `Result`). Number of columns.
    pub fn columns(self: *const Result) usize {
        return self._col_count;
    }

    /// Deprecated: use `query` (see `Result`). Name of column `col`; "" when out of range.
    pub fn columnName(self: *const Result, col: usize) []const u8 {
        if (col >= self._col_count) return "";
        return self._col_names[col];
    }

    /// Deprecated: use `query` (see `Result`). Always 0: the type is not kept.
    pub fn columnTypeOid(_: *const Result, _: usize) i32 {
        return 0;
    }

    /// Deprecated: use `query` (see `Result`). The number of rows returned, the same as
    /// `rows()`; not the count of rows an UPDATE or DELETE changed.
    pub fn affectedRows(self: *const Result) usize {
        return self._row_count;
    }

    /// Deprecated: use `query` (see `Result`). The value at `row`, `col` as text; "" for
    /// NULL or out of range.
    pub fn getValue(self: *const Result, row: usize, col: usize) []const u8 {
        if (row >= self._row_count or col >= self._col_count) return "";
        return self._values[row * self._col_count + col];
    }

    /// Deprecated: use `query` (see `Result`). The value of column `name` in `row`; ""
    /// for NULL or an unknown column.
    pub fn get(self: *const Result, row: usize, comptime name: []const u8) []const u8 {
        for (self._col_names, 0..) |n, i| {
            if (std.mem.eql(u8, n, name)) return self.getValue(row, i);
        }
        return "";
    }

    /// Deprecated: use `query` (see `Result`). True for NULL and for an empty string.
    pub fn isNull(self: *const Result, row: usize, col: usize) bool {
        return self.getValue(row, col).len == 0;
    }

    /// Deprecated: use `query` (see `Result`). Every row as a `T`, allocated with
    /// `alloc`. A number that does not parse becomes 0.
    pub fn mapAll(self: *Result, comptime T: type, alloc: std.mem.Allocator) ![]T {
        const items = try alloc.alloc(T, self._row_count);
        for (items, 0..) |*item, row| {
            item.* = try mapResultRow(T, self, row, alloc);
        }
        return items;
    }

    /// Deprecated: use `query` (see `Result`). The first row as a `T`, or null without rows.
    pub fn mapOne(self: *Result, comptime T: type, alloc: std.mem.Allocator) !?T {
        if (self._row_count == 0) return null;
        return try mapResultRow(T, self, 0, alloc);
    }
};

fn mapResultRow(comptime T: type, result: *const Result, row: usize, alloc: std.mem.Allocator) !T {
    var item: T = undefined;
    const info2 = @typeInfo(T).@"struct";
    inline for (info2.field_names, info2.field_types) |field_name, field_type| {
        var col_idx: ?usize = null;
        for (0..result._col_count) |i| {
            if (std.mem.eql(u8, result._col_names[i], field_name)) {
                col_idx = i;
                break;
            }
        }
        const raw = if (col_idx) |ci| result.getValue(row, ci) else "";
        @field(item, field_name) = try parseField(field_type, raw, alloc);
    }
    return item;
}

fn parseField(comptime T: type, raw: []const u8, alloc: std.mem.Allocator) !T {
    const info = @typeInfo(T);
    if (info == .optional) {
        const Child = info.optional.child;
        if (raw.len == 0) return null;
        return try parseField(Child, raw, alloc);
    }
    if (info == .@"enum") {
        return std.meta.stringToEnum(T, raw) orelse error.InvalidEnumValue;
    }
    return switch (T) {
        []const u8 => try alloc.dupe(u8, raw),
        bool => raw.len > 0 and (raw[0] == 't' or raw[0] == 'T' or raw[0] == '1'),
        i8, i16, i32, i64 => std.fmt.parseInt(T, raw, 10) catch 0,
        u8, u16, u32, u64 => std.fmt.parseInt(T, raw, 10) catch 0,
        f32, f64 => std.fmt.parseFloat(T, raw) catch 0.0,
        else => @compileError("parseField: unsupported type " ++ @typeName(T)),
    };
}

fn collectResult(pg_result: *pg_lib.Result, arena: std.heap.ArenaAllocator) !Result {
    var owned_arena = arena;
    errdefer owned_arena.deinit();
    const aa = owned_arena.allocator();

    const num_cols = pg_result.number_of_columns;

    const col_names = try aa.alloc([]const u8, num_cols);
    for (pg_result.column_names, 0..) |name, i| {
        col_names[i] = try aa.dupe(u8, name);
    }

    var values_list = std.ArrayListUnmanaged([]const u8).empty;
    var row_count: usize = 0;

    while (try pg_result.next()) |row| {
        for (0..num_cols) |col| {
            const value = row.values[col];
            const text = if (value.is_null)
                ""
            else
                try cellToText(aa, value.data, row.oids[col]);
            try values_list.append(aa, text);
        }
        row_count += 1;
    }

    return Result{
        ._arena = owned_arena,
        ._col_names = col_names,
        ._values = try values_list.toOwnedSlice(aa),
        ._row_count = row_count,
        ._col_count = num_cols,
    };
}

fn cellToText(arena: std.mem.Allocator, data: []const u8, oid: i32) ![]const u8 {
    return switch (oid) {
        21 => try std.fmt.allocPrint(arena, "{d}", .{std.mem.readInt(i16, data[0..2], .big)}),
        23 => try std.fmt.allocPrint(arena, "{d}", .{std.mem.readInt(i32, data[0..4], .big)}),
        20 => try std.fmt.allocPrint(arena, "{d}", .{std.mem.readInt(i64, data[0..8], .big)}),
        16 => if (data.len > 0 and data[0] == 1) "t" else "f",
        700 => blk: {
            const bits = std.mem.readInt(u32, data[0..4], .big);
            const f: f32 = @bitCast(bits);
            break :blk try std.fmt.allocPrint(arena, "{d}", .{f});
        },
        701 => blk: {
            const bits = std.mem.readInt(u64, data[0..8], .big);
            const f: f64 = @bitCast(bits);
            break :blk try std.fmt.allocPrint(arena, "{d}", .{f});
        },
        else => try arena.dupe(u8, data),
    };
}

// ── Tests ───────────────────────────────────────────────────────────────────

var test_threaded: ?std.Io.Threaded = null;

fn initTestDb(allocator: std.mem.Allocator) !void {
    if (test_threaded == null) {
        test_threaded = std.Io.Threaded.init(allocator, .{});
    }
    const io = test_threaded.?.io();
    try init(allocator, io, .{
        .host = null,
        .database = null,
        .user = null,
        .password = null,
    });
}

test "query - integer param" {
    try initTestDb(std.testing.allocator);
    defer deinit();

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const result = try query(i32, arena.allocator(), "SELECT $1::integer", .{@as(i32, 42)});
    try std.testing.expectEqual(42, result);
}

test "query - bool param" {
    try initTestDb(std.testing.allocator);
    defer deinit();

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const Row = struct { val: bool };
    const rows = try query(Row, arena.allocator(), "SELECT $1::boolean AS val", .{true});
    try std.testing.expectEqual(1, rows.len);
    try std.testing.expect(rows[0].val);
}

test "query - text param" {
    try initTestDb(std.testing.allocator);
    defer deinit();

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const Row = struct { val: []const u8 };
    const rows = try query(Row, arena.allocator(), "SELECT $1::text AS val", .{"hello"});
    try std.testing.expectEqual(1, rows.len);
    try std.testing.expectEqualStrings("hello", rows[0].val);
}

test "execRaw - multiple statements" {
    try initTestDb(std.testing.allocator);
    defer deinit();

    try execRaw("CREATE TEMP TABLE raw_test (id integer); INSERT INTO raw_test VALUES (1), (2), (3)");
    defer execRaw("DROP TABLE IF EXISTS raw_test") catch {};

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const Row = struct { id: i32 };
    const rows = try query(Row, arena.allocator(), "SELECT id FROM raw_test ORDER BY id", .{});
    try std.testing.expectEqual(3, rows.len);
    try std.testing.expectEqual(1, rows[0].id);
    try std.testing.expectEqual(3, rows[2].id);
}

test "transaction - commit" {
    try initTestDb(std.testing.allocator);
    defer deinit();

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    try execRaw("CREATE TEMP TABLE tx_test (id integer)");
    defer execRaw("DROP TABLE IF EXISTS tx_test") catch {};

    var tx = try begin();
    defer tx.rollback();

    try tx.query(void, arena.allocator(), "INSERT INTO tx_test VALUES ($1)", .{@as(i32, 99)});
    try tx.commit();

    const Row = struct { id: i32 };
    const rows = try query(Row, arena.allocator(), "SELECT id FROM tx_test", .{});
    try std.testing.expectEqual(1, rows.len);
    try std.testing.expectEqual(99, rows[0].id);
}

test "queryOne - single row return" {
    try initTestDb(std.testing.allocator);
    defer deinit();

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    try execRaw("CREATE TEMP TABLE one_test (id integer, label text)");
    defer execRaw("DROP TABLE IF EXISTS one_test") catch {};

    try execRaw("INSERT INTO one_test VALUES (1, 'alpha'), (2, 'beta'), (3, 'gamma')");

    const Row = struct { id: i32, label: []const u8 };
    const row = try queryOne(Row, arena.allocator(), "SELECT id, label FROM one_test WHERE id = $1", .{@as(i32, 2)});
    try std.testing.expect(row != null);
    if (row) |r| {
        try std.testing.expectEqual(2, r.id);
        try std.testing.expectEqualStrings("beta", r.label);
    }

    const missing = try queryOne(Row, arena.allocator(), "SELECT id, label FROM one_test WHERE id = $1", .{@as(i32, 99)});
    try std.testing.expect(missing == null);
}

test "queryExecute - DDL statement" {
    try initTestDb(std.testing.allocator);
    defer deinit();

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    try queryExecute(void, arena.allocator(), "CREATE TEMP TABLE ddl_test (x integer)");
    defer execRaw("DROP TABLE IF EXISTS ddl_test") catch {};

    try queryExecute(void, arena.allocator(), "INSERT INTO ddl_test VALUES (10), (20), (30)");

    const Row = struct { x: i32 };
    const rows = try query(Row, arena.allocator(), "SELECT x FROM ddl_test ORDER BY x", .{});
    try std.testing.expectEqual(3, rows.len);
    try std.testing.expectEqual(10, rows[0].x);
    try std.testing.expectEqual(30, rows[2].x);
}

test "transaction - rollback" {
    try initTestDb(std.testing.allocator);
    defer deinit();

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    try execRaw("CREATE TEMP TABLE rb_test (id integer)");
    defer execRaw("DROP TABLE IF EXISTS rb_test") catch {};

    {
        var tx = try begin();
        try tx.query(void, arena.allocator(), "INSERT INTO rb_test VALUES ($1)", .{@as(i32, 42)});
        tx.rollback();
    }

    const Row = struct { id: i32 };
    const rows = try query(Row, arena.allocator(), "SELECT id FROM rb_test", .{});
    try std.testing.expectEqual(0, rows.len);
}

test "Database bridge - exec via vtable" {
    try initTestDb(std.testing.allocator);
    defer deinit();

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var driver = PgDriver{};
    const db = driver.database();

    try db.exec("CREATE TEMP TABLE bridge_test (val integer)");
    defer execRaw("DROP TABLE IF EXISTS bridge_test") catch {};

    try db.exec("INSERT INTO bridge_test VALUES (100)");

    const Row = struct { val: i32 };
    const rows = try query(Row, arena.allocator(), "SELECT val FROM bridge_test", .{});
    try std.testing.expectEqual(1, rows.len);
    try std.testing.expectEqual(100, rows[0].val);
}

test "mapRow - i64 and optional fields" {
    try initTestDb(std.testing.allocator);
    defer deinit();

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    try execRaw("CREATE TEMP TABLE opt_test (bigval bigint, maybe text)");
    defer execRaw("DROP TABLE IF EXISTS opt_test") catch {};

    try execRaw("INSERT INTO opt_test VALUES (9000000000000, 'hello'), (42, NULL)");

    const Row = struct {
        bigval: i64,
        maybe: ?[]const u8,
    };

    const rows = try query(Row, arena.allocator(), "SELECT bigval, maybe FROM opt_test ORDER BY bigval", .{});
    try std.testing.expectEqual(2, rows.len);

    try std.testing.expectEqual(@as(i64, 42), rows[0].bigval);
    try std.testing.expect(rows[0].maybe == null);

    try std.testing.expectEqual(@as(i64, 9000000000000), rows[1].bigval);
    try std.testing.expectEqualStrings("hello", rows[1].maybe.?);
}

test "DbConfig - defaults" {
    const dbcfg = DbConfig{};
    try std.testing.expect(dbcfg.host == null);
    try std.testing.expect(dbcfg.port == null);
    try std.testing.expect(dbcfg.database == null);
    try std.testing.expect(dbcfg.user == null);
    try std.testing.expect(dbcfg.password == null);
    try std.testing.expect(dbcfg.pool_size == null);
    try std.testing.expect(dbcfg.pool_timeout_ms == null);
    try std.testing.expect(dbcfg.statement_timeout_ms == null);
}

test "init and deinit lifecycle" {
    // init with explicit config, then deinit
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var threaded = std.Io.Threaded.init_single_threaded;
    const io = threaded.io();

    try init(arena.allocator(), io, .{
        .host = null,
        .database = null,
        .user = null,
        .password = null,
    });
    defer deinit();

    // verify pool is active by running a query
    const result = try query(i32, arena.allocator(), "SELECT $1::integer", .{@as(i32, 77)});
    try std.testing.expectEqual(77, result);
}

test "array parameter - ANY() query" {
    try initTestDb(std.testing.allocator);
    defer deinit();

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    try execRaw("CREATE TEMP TABLE any_test (id integer, name text)");
    defer execRaw("DROP TABLE IF EXISTS any_test") catch {};

    try execRaw("INSERT INTO any_test VALUES (1, 'one'), (2, 'two'), (3, 'three'), (4, 'four'), (5, 'five')");

    const ids = &[_]i32{ 2, 4 };
    const Row = struct { id: i32, name: []const u8 };
    const rows = try query(
        Row,
        arena.allocator(),
        "SELECT id, name FROM any_test WHERE id = ANY($1) ORDER BY id",
        .{ids.*},
    );
    try std.testing.expectEqual(2, rows.len);
    try std.testing.expectEqual(2, rows[0].id);
    try std.testing.expectEqualStrings("two", rows[0].name);
    try std.testing.expectEqual(4, rows[1].id);
    try std.testing.expectEqualStrings("four", rows[1].name);
}

// ── Transactions: pinned connection, no pool-level BEGIN/COMMIT ─────────────

fn countRows(arena: std.mem.Allocator, table: []const u8) !usize {
    const sql = try std.fmt.allocPrint(arena, "SELECT count(*)::integer FROM {s}", .{table});
    return @intCast(try query(i32, arena, sql, .{}));
}

test "fake transaction: pool-level BEGIN/ROLLBACK can't wrap later statements" {
    // The pattern: pg.exec("BEGIN") ... pg.exec("ROLLBACK"). Each call
    // takes its own pooled connection, so the INSERT between them autocommits
    // and survives the ROLLBACK. Pool-level transaction control must be refused.
    try initTestDb(std.testing.allocator);
    defer deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    try execRaw("DROP TABLE IF EXISTS spider_fake_tx; CREATE TABLE spider_fake_tx (id integer)");
    defer execRaw("DROP TABLE IF EXISTS spider_fake_tx") catch {};

    if (exec("BEGIN", .{})) |_| {
        try exec("INSERT INTO spider_fake_tx VALUES (1)", .{});
        exec("ROLLBACK", .{}) catch {};
        const n = try countRows(arena.allocator(), "spider_fake_tx");
        std.debug.print("\n  pg.exec(\"BEGIN\") accepted; row count after ROLLBACK = {d} (expected 0 in a real transaction)\n", .{n});
        return error.TestUnexpectedResult;
    } else |err| {
        try std.testing.expectEqual(error.UseBeginForTransactions, err);
    }
}

test "fake transaction: every pool-level entry point refuses transaction control" {
    try initTestDb(std.testing.allocator);
    defer deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const stmts = [_][]const u8{ "BEGIN", "begin", "  BEGIN;", "START TRANSACTION", "BEGIN ISOLATION LEVEL SERIALIZABLE", "COMMIT", "END", "ROLLBACK", "abort", "SAVEPOINT s1", "RELEASE SAVEPOINT s1", "-- note\nBEGIN", "/* c */ COMMIT" };
    for (stmts) |sql| {
        try std.testing.expectError(error.UseBeginForTransactions, exec(sql, .{}));
        try std.testing.expectError(error.UseBeginForTransactions, query(void, a, sql, .{}));
        try std.testing.expectError(error.UseBeginForTransactions, queryOne(i32, a, sql, .{}));
        try std.testing.expectError(error.UseBeginForTransactions, queryOneExecute(i32, a, sql));
        try std.testing.expectError(error.UseBeginForTransactions, queryWith(sql, .{}));
    }
}

test "fake transaction: multi-statement calls must be balanced on their one connection" {
    try initTestDb(std.testing.allocator);
    defer deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    try execRaw("DROP TABLE IF EXISTS spider_multi_tx; CREATE TABLE spider_multi_tx (id integer)");
    defer execRaw("DROP TABLE IF EXISTS spider_multi_tx") catch {};

    // Balanced: runs on one connection, genuinely transactional.
    try queryExecute(void, arena.allocator(), "BEGIN; INSERT INTO spider_multi_tx VALUES (1); INSERT INTO spider_multi_tx VALUES (2); COMMIT");
    try std.testing.expectEqual(@as(usize, 2), try countRows(arena.allocator(), "spider_multi_tx"));
    try execRaw("BEGIN; INSERT INTO spider_multi_tx VALUES (3); ROLLBACK");
    try std.testing.expectEqual(@as(usize, 2), try countRows(arena.allocator(), "spider_multi_tx"));

    // Unbalanced: would hand an in-transaction connection back to the pool.
    try std.testing.expectError(error.UseBeginForTransactions, execRaw("BEGIN; INSERT INTO spider_multi_tx VALUES (4)"));
    try std.testing.expectError(error.UseBeginForTransactions, queryExecute(void, arena.allocator(), "INSERT INTO spider_multi_tx VALUES (5); COMMIT"));
    try std.testing.expectEqual(@as(usize, 2), try countRows(arena.allocator(), "spider_multi_tx"));
}

test "begin(): statements share one pinned connection and are invisible until commit" {
    try initTestDb(std.testing.allocator);
    defer deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try execRaw("DROP TABLE IF EXISTS spider_pin_tx; CREATE TABLE spider_pin_tx (id integer)");
    defer execRaw("DROP TABLE IF EXISTS spider_pin_tx") catch {};

    var tx = try begin();
    defer tx.rollback();
    const pid_1 = try tx.queryOne(i32, a, "SELECT pg_backend_pid()", .{});
    try tx.query(void, a, "INSERT INTO spider_pin_tx VALUES (1)", .{});
    const pid_2 = try tx.queryOne(i32, a, "SELECT pg_backend_pid()", .{});
    try std.testing.expectEqual(pid_1.?, pid_2.?);

    // Another pooled connection must not see the uncommitted row.
    try std.testing.expectEqual(@as(usize, 0), try countRows(a, "spider_pin_tx"));
    // The transaction itself does.
    try std.testing.expectEqual(@as(i32, 1), (try tx.queryOne(i32, a, "SELECT count(*)::integer FROM spider_pin_tx", .{})).?);

    try tx.commit();
    try std.testing.expectEqual(@as(usize, 1), try countRows(a, "spider_pin_tx"));
}

test "begin(): commit twice is an error, rollback after commit is a no-op" {
    try initTestDb(std.testing.allocator);
    defer deinit();
    var tx = try begin();
    try tx.commit();
    try std.testing.expectError(error.TransactionAlreadyFinished, tx.commit());
    tx.rollback();
}

test "begin(): failed statement aborts the tx; rollback returns the SAME connection clean" {
    try initTestDb(std.testing.allocator);
    defer deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var pid_in_tx: i32 = 0;
    {
        var tx = try begin();
        defer tx.rollback();
        pid_in_tx = (try tx.queryOne(i32, a, "SELECT pg_backend_pid()", .{})).?;
        try std.testing.expectError(error.DivisionByZero, tx.query(void, a, "SELECT 1/0", .{}));
        // Postgres refuses everything until the transaction ends; say so clearly.
        try std.testing.expectError(error.TransactionAborted, tx.query(void, a, "SELECT 1", .{}));
        try std.testing.expectError(error.TransactionAborted, tx.queryOne(i32, a, "SELECT 1", .{}));
        try std.testing.expectError(error.TransactionAborted, tx.commit());
    }
    // The pool is LIFO: the next acquire gets the connection just released.
    // Same backend pid == it was rolled back and reused, not torn down and
    // reconnected (what happened when rollback sent ROLLBACK via exec()).
    const pid_after = try query(i32, a, "SELECT pg_backend_pid()", .{});
    try std.testing.expectEqual(pid_in_tx, pid_after);
    for (0..20) |_| try std.testing.expectEqual(@as(i32, 7), try query(i32, a, "SELECT 7", .{}));
}

const TxInput = struct { a: i32, b: i32 };

fn insertPair(tx: *Transaction, in: TxInput) !i32 {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try tx.query(void, arena.allocator(), "INSERT INTO spider_helper_tx VALUES ($1)", .{in.a});
    try tx.query(void, arena.allocator(), "INSERT INTO spider_helper_tx VALUES ($1)", .{in.b});
    return in.a + in.b;
}

fn insertThenFail(tx: *Transaction, in: TxInput) !i32 {
    _ = try insertPair(tx, in);
    return error.BusinessRuleViolated;
}

test "transaction(): commits on success and returns the body's value" {
    try initTestDb(std.testing.allocator);
    defer deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    try execRaw("DROP TABLE IF EXISTS spider_helper_tx; CREATE TABLE spider_helper_tx (id integer)");
    defer execRaw("DROP TABLE IF EXISTS spider_helper_tx") catch {};

    const sum = try transaction(i32, TxInput{ .a = 1, .b = 2 }, insertPair);
    try std.testing.expectEqual(@as(i32, 3), sum);
    try std.testing.expectEqual(@as(usize, 2), try countRows(arena.allocator(), "spider_helper_tx"));
}

test "transaction(): rolls back everything when the body returns an error" {
    try initTestDb(std.testing.allocator);
    defer deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    try execRaw("DROP TABLE IF EXISTS spider_helper_tx; CREATE TABLE spider_helper_tx (id integer)");
    defer execRaw("DROP TABLE IF EXISTS spider_helper_tx") catch {};

    try std.testing.expectError(error.BusinessRuleViolated, transaction(i32, TxInput{ .a = 1, .b = 2 }, insertThenFail));
    try std.testing.expectEqual(@as(usize, 0), try countRows(arena.allocator(), "spider_helper_tx"));
}

test "txControl: classifier" {
    try std.testing.expectEqual(TxControl.open, txControl("BEGIN"));
    try std.testing.expectEqual(TxControl.open, txControl("\n\t begin work"));
    try std.testing.expectEqual(TxControl.open, txControl("START TRANSACTION READ ONLY"));
    try std.testing.expectEqual(TxControl.close, txControl("commit"));
    try std.testing.expectEqual(TxControl.close, txControl("END"));
    try std.testing.expectEqual(TxControl.close, txControl("ROLLBACK"));
    try std.testing.expectEqual(TxControl.close, txControl("abort;"));
    try std.testing.expectEqual(TxControl.inside, txControl("SAVEPOINT a"));
    try std.testing.expectEqual(TxControl.inside, txControl("ROLLBACK TO SAVEPOINT a"));
    try std.testing.expectEqual(TxControl.inside, txControl("release a"));
    try std.testing.expectEqual(TxControl.open, txControl("-- c\n/* d */ BEGIN"));
    // Not transaction control:
    try std.testing.expectEqual(TxControl.none, txControl("COMMIT PREPARED 'x'"));
    try std.testing.expectEqual(TxControl.none, txControl("ROLLBACK PREPARED 'x'"));
    try std.testing.expectEqual(TxControl.none, txControl("SELECT 'BEGIN'"));
    try std.testing.expectEqual(TxControl.none, txControl("DO $$ BEGIN PERFORM 1; END $$"));
    try std.testing.expectEqual(TxControl.none, txControl("BEGINNING"));
    try std.testing.expectEqual(TxControl.none, txControl("INSERT INTO t VALUES ('commit')"));
    try std.testing.expectEqual(TxControl.none, txControl("start"));
    try std.testing.expectEqual(TxControl.none, txControl(""));
    try std.testing.expectEqual(TxControl.none, txControl("/* unterminated"));
}

// ── Typed errors ────────────────────────────────────────────────────────────

fn setupErrTables(a: std.mem.Allocator) !void {
    _ = a;
    try execRaw("DROP TABLE IF EXISTS spider_err_child; DROP TABLE IF EXISTS spider_err_parent");
    try execRaw("CREATE TABLE spider_err_parent (id integer PRIMARY KEY, email text UNIQUE, qty integer NOT NULL DEFAULT 0 CHECK (qty >= 0), code varchar(3))");
    try execRaw("CREATE TABLE spider_err_child (id integer PRIMARY KEY, parent_id integer NOT NULL REFERENCES spider_err_parent(id))");
    try query(void, std.testing.allocator, "INSERT INTO spider_err_parent (id, email) VALUES (1, 'ann@example.com')", .{});
}

fn dropErrTables() void {
    execRaw("DROP TABLE IF EXISTS spider_err_child; DROP TABLE IF EXISTS spider_err_parent") catch {};
}

test "typed errors: SQLSTATE classes map to specific errors, lastError has the details" {
    try initTestDb(std.testing.allocator);
    defer deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try setupErrTables(a);
    defer dropErrTables();

    // 23505
    try std.testing.expectError(error.UniqueViolation, query(void, a, "INSERT INTO spider_err_parent (id, email) VALUES (2, 'ann@example.com')", .{}));
    const info = lastError().?;
    try std.testing.expectEqualStrings("23505", info.code);
    try std.testing.expectEqualStrings("spider_err_parent_email_key", info.constraint.?);
    try std.testing.expectEqualStrings("spider_err_parent", info.table.?);
    try std.testing.expect(std.mem.indexOf(u8, info.detail.?, "ann@example.com") != null);

    // 23503, 23502, 23514
    try std.testing.expectError(error.ForeignKeyViolation, query(void, a, "INSERT INTO spider_err_child VALUES (1, 999)", .{}));
    try std.testing.expectEqualStrings("spider_err_child_parent_id_fkey", lastError().?.constraint.?);
    try std.testing.expectError(error.NotNullViolation, query(void, a, "INSERT INTO spider_err_child (id) VALUES (2)", .{}));
    try std.testing.expectEqualStrings("parent_id", lastError().?.column.?);
    try std.testing.expectError(error.CheckViolation, query(void, a, "INSERT INTO spider_err_parent (id, qty) VALUES (3, -1)", .{}));

    // 22P02 via a parameter, 22001, 22012 (mid-stream), 42601, 42P01
    const Row = struct { id: []const u8 };
    try std.testing.expectError(error.InvalidTextRepresentation, query(Row, a, "SELECT 'not-a-uuid'::uuid::text AS id", .{}));
    // A uuid *parameter* is validated by the driver before it's sent.
    try std.testing.expectError(error.InvalidUUID, query(Row, a, "SELECT $1::uuid::text AS id", .{"not-a-uuid"}));
    try std.testing.expectError(error.StringDataRightTruncation, query(void, a, "INSERT INTO spider_err_parent (id, code) VALUES (4, 'toolong')", .{}));
    try std.testing.expectError(error.DivisionByZero, query(struct { v: i32 }, a, "SELECT 10 / (2 - g) AS v FROM generate_series(1, 3) g", .{}));
    try std.testing.expectError(error.SqlSyntaxError, query(void, a, "SELEC 1", .{}));
    try std.testing.expectError(error.UndefinedTable, query(void, a, "SELECT * FROM spider_no_such_table", .{}));
    try std.testing.expect(isDbError(error.UniqueViolation));
    try std.testing.expect(!isDbError(error.OutOfMemory));

    // The pool is healthy after all of the above.
    try std.testing.expectEqual(@as(i32, 1), try query(i32, a, "SELECT 1", .{}));
}

test "typed errors: RAISE EXCEPTION from a trigger, and inside a transaction" {
    try initTestDb(std.testing.allocator);
    defer deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try setupErrTables(a);
    defer dropErrTables();

    try std.testing.expectError(error.RaisedException, query(void, a,
        \\DO $$ BEGIN RAISE EXCEPTION 'blocked by rule' USING ERRCODE = 'P0001'; END $$
    , .{}));
    try std.testing.expectEqualStrings("blocked by rule", lastError().?.message);

    var tx = try begin();
    defer tx.rollback();
    try std.testing.expectError(error.UniqueViolation, tx.query(void, a, "INSERT INTO spider_err_parent (id, email) VALUES (9, 'ann@example.com')", .{}));
    try std.testing.expectError(error.TransactionAborted, tx.query(void, a, "SELECT 1", .{}));
}

test "errorForCode: classes" {
    try std.testing.expectEqual(DbError.UniqueViolation, errorForCode("23505"));
    try std.testing.expectEqual(DbError.IntegrityConstraintViolation, errorForCode("23000"));
    try std.testing.expectEqual(DbError.DataException, errorForCode("22023"));
    try std.testing.expectEqual(DbError.SerializationFailure, errorForCode("40001"));
    try std.testing.expectEqual(DbError.PG, errorForCode("XX000"));
}

// ── Decoding ────────────────────────────────────────────────────────────────

test "decode: uuid, timestamps, date, time, numeric, jsonb, bool as readable text" {
    try initTestDb(std.testing.allocator);
    defer deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const Row = struct {
        id: []const u8,
        ts: []const u8,
        tstz: []const u8,
        d: []const u8,
        t: []const u8,
        n: []const u8,
        neg: []const u8,
        j: []const u8,
        b: []const u8,
        i: []const u8,
    };
    const rows = try query(Row, arena.allocator(),
        \\SELECT 'a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11'::uuid AS id,
        \\       '2026-09-26 18:40:33.183'::timestamp AS ts,
        \\       '2026-09-26 15:40:33.183-03'::timestamptz AS tstz,
        \\       '2026-09-26'::date AS d,
        \\       '07:05:09'::time AS t,
        \\       123.4500::numeric AS n,
        \\       -0.05::numeric AS neg,
        \\       '{"a": [1, 2]}'::jsonb AS j,
        \\       true AS b,
        \\       42::bigint AS i
    , .{});
    const r = rows[0];
    try std.testing.expectEqualStrings("a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11", r.id);
    try std.testing.expectEqualStrings("2026-09-26T18:40:33.183", r.ts);
    try std.testing.expectEqualStrings("2026-09-26T18:40:33.183Z", r.tstz);
    try std.testing.expectEqualStrings("2026-09-26", r.d);
    try std.testing.expectEqualStrings("07:05:09", r.t);
    try std.testing.expectEqualStrings("123.4500", r.n);
    try std.testing.expectEqualStrings("-0.05", r.neg);
    try std.testing.expectEqualStrings("{\"a\": [1, 2]}", r.j);
    try std.testing.expectEqualStrings("true", r.b);
    try std.testing.expectEqualStrings("42", r.i);
}

test "decode: numbers from numeric/sum/text, overflow is an error not a panic" {
    try initTestDb(std.testing.allocator);
    defer deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Row = struct { total: i64, avg: f64, small: i16, txt: i32 };
    const rows = try query(Row, a, "SELECT sum(x)::numeric AS total, avg(x) AS avg, 7::int2 AS small, '12'::text AS txt FROM (VALUES (1), (2), (4)) v(x)", .{});
    try std.testing.expectEqual(@as(i64, 7), rows[0].total);
    try std.testing.expect(@abs(rows[0].avg - 7.0 / 3.0) < 1e-9);
    try std.testing.expectEqual(@as(i16, 7), rows[0].small);
    try std.testing.expectEqual(@as(i32, 12), rows[0].txt);

    try std.testing.expectEqual(@as(i64, 5_000_000_000), try query(i64, a, "SELECT 5000000000::bigint", .{}));
    try std.testing.expectError(error.IntegerOverflow, query(struct { v: i32 }, a, "SELECT 5000000000::bigint AS v", .{}));
    try std.testing.expectError(error.TypeMismatch, query(struct { v: i32 }, a, "SELECT 1.5::numeric AS v", .{}));
    try std.testing.expectError(error.TypeMismatch, query(struct { v: i64 }, a, "SELECT now() AS v", .{}));
}

// ── Missing columns / NULLs ─────────────────────────────────────────────────

test "mapping: missing column and NULL into non-optional fail by default" {
    try initTestDb(std.testing.allocator);
    defer deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectError(error.ColumnMissing, query(struct { id: i32, carrier: []const u8 }, a, "SELECT 1 AS id", .{}));
    try std.testing.expectError(error.UnexpectedNull, query(struct { name: []const u8 }, a, "SELECT NULL::text AS name", .{}));
    try std.testing.expectError(error.UnexpectedNull, queryOne(struct { n: i32 }, a, "SELECT NULL::int AS n", .{}));
}

test "mapping: optional -> null, declared default -> default" {
    try initTestDb(std.testing.allocator);
    defer deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const Row = struct { id: i32, note: ?[]const u8, label: []const u8 = "n/a", count: i32 = -1, missing_opt: ?i32 };
    const rows = try query(Row, arena.allocator(), "SELECT 1 AS id, NULL::text AS note, NULL::text AS label", .{});
    try std.testing.expectEqual(@as(i32, 1), rows[0].id);
    try std.testing.expect(rows[0].note == null);
    try std.testing.expectEqualStrings("n/a", rows[0].label);
    try std.testing.expectEqual(@as(i32, -1), rows[0].count);
    try std.testing.expect(rows[0].missing_opt == null);
}

test "mapping: .warn mode keeps the old zero values (migration aid)" {
    try initTestDb(std.testing.allocator);
    defer deinit();
    mapping_mode = .warn;
    defer mapping_mode = .fail;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const rows = try query(struct { id: i32, carrier: []const u8, n: i32 }, arena.allocator(), "SELECT 1 AS id, NULL::int AS n", .{});
    try std.testing.expectEqualStrings("", rows[0].carrier);
    try std.testing.expectEqual(@as(i32, 0), rows[0].n);
}

test "mapping: dates and timestamps before 1970 come as text too (birth dates)" {
    try initTestDb(std.testing.allocator);
    defer deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const Row = struct { d: []const u8, ts: []const u8, tstz: []const u8 };
    const r = (try queryOne(Row, a,
        \\SELECT '1965-03-02'::date AS d,
        \\       '1965-03-02 10:20:30.456'::timestamp AS ts,
        \\       '1969-12-31 23:59:59.999+00'::timestamptz AS tstz
    , .{})).?;
    try std.testing.expectEqualStrings("1965-03-02", r.d);
    try std.testing.expectEqualStrings("1965-03-02T10:20:30.456", r.ts);
    try std.testing.expectEqualStrings("1969-12-31T23:59:59.999Z", r.tstz);

    // Leap days, the first day of the calendar, and what still works.
    const Dates = struct { a: []const u8, b: []const u8, c: []const u8, e: []const u8 };
    const dates = (try queryOne(Dates, a,
        \\SELECT '1900-03-01'::date AS a, '1904-02-29'::date AS b,
        \\       '0001-01-01'::date AS c, '2024-02-29'::date AS e
    , .{})).?;
    try std.testing.expectEqualStrings("1900-03-01", dates.a);
    try std.testing.expectEqualStrings("1904-02-29", dates.b);
    try std.testing.expectEqualStrings("0001-01-01", dates.c);
    try std.testing.expectEqualStrings("2024-02-29", dates.e);
}

test "civilFromDays: days since 1970-01-01, either side of it" {
    try std.testing.expectEqual(Civil{ .year = 1970, .month = 1, .day = 1 }, civilFromDays(0));
    try std.testing.expectEqual(Civil{ .year = 1969, .month = 12, .day = 31 }, civilFromDays(-1));
    try std.testing.expectEqual(Civil{ .year = 2000, .month = 1, .day = 1 }, civilFromDays(10957));
    try std.testing.expectEqual(Civil{ .year = 1965, .month = 3, .day = 2 }, civilFromDays(-1766));
    try std.testing.expectEqual(Civil{ .year = 2000, .month = 2, .day = 29 }, civilFromDays(11016));
    try std.testing.expectEqual(Civil{ .year = 1, .month = 1, .day = 1 }, civilFromDays(-719162));
}

test "array: a list of values for ANY($1), and a plain slice does the same" {
    try initTestDb(std.testing.allocator);
    defer deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const sql = "SELECT count(*) FROM generate_series(1, 5) AS g WHERE g = ANY($1)";
    const ids = [_]i32{ 2, 4, 9 };
    try std.testing.expectEqual(@as(i64, 2), try query(i64, a, sql, .{array(i32, &ids)}));
    try std.testing.expectEqual(@as(i64, 2), try query(i64, a, sql, .{@as([]const i32, &ids)}));

    const names = [_][]const u8{ "ann", "bea" };
    const text_sql = "SELECT count(*) FROM (VALUES ('ann'), ('carl')) AS t(name) WHERE name = ANY($1)";
    try std.testing.expectEqual(@as(i64, 1), try query(i64, a, text_sql, .{array([]const u8, &names)}));
}

test "queryExecute - a script that fails inside its own BEGIN is rolled back, and the connection is kept" {
    if (test_threaded == null) test_threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    try init(std.testing.allocator, test_threaded.?.io(), .{ .pool_size = 1 });
    defer deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try execRaw("DROP TABLE IF EXISTS spider_script_tx; CREATE TABLE spider_script_tx (id integer PRIMARY KEY)");
    defer execRaw("DROP TABLE IF EXISTS spider_script_tx") catch {};
    const pid_before = try query(i32, a, "SELECT pg_backend_pid()", .{});

    // The second INSERT repeats the key: the script stops there, inside
    // its transaction.
    try std.testing.expectError(error.UniqueViolation, queryExecute(void, a, "BEGIN; INSERT INTO spider_script_tx VALUES (1); INSERT INTO spider_script_tx VALUES (1); COMMIT"));
    try std.testing.expectError(error.UniqueViolation, execRaw("BEGIN; INSERT INTO spider_script_tx VALUES (2); INSERT INTO spider_script_tx VALUES (2); COMMIT"));

    // Nothing of it stayed, and the one connection of the pool is the same
    // one, ready for the next statement: it was not left mid-transaction
    // for the pool to throw away and open again.
    try std.testing.expectEqual(@as(usize, 0), try countRows(a, "spider_script_tx"));
    try std.testing.expectEqual(pid_before, try query(i32, a, "SELECT pg_backend_pid()", .{}));
}

test "queryWith (deprecated) - a failure is a typed error with lastError(), like every other call" {
    try initTestDb(std.testing.allocator);
    defer deinit();

    // Fails while the rows are read, not when the statement is sent.
    try std.testing.expectError(error.DivisionByZero, queryWith("SELECT 1 / (2 - g) AS v FROM generate_series(1, 3) AS g", .{}));
    try std.testing.expectEqualStrings("22012", lastError().?.code);
}

test "mapping: an array column becomes a slice field" {
    try initTestDb(std.testing.allocator);
    defer deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const Room = struct { name: []const u8, features: []const []const u8, floors: []const i32 };
    const room = (try queryOne(Room, a, "SELECT 'Atlas'::text AS name, ARRAY['projector', 'video call']::text[] AS features, ARRAY[1, 2, 3]::int4[] AS floors", .{})).?;
    try std.testing.expectEqual(@as(usize, 2), room.features.len);
    try std.testing.expectEqualStrings("projector", room.features[0]);
    try std.testing.expectEqualStrings("video call", room.features[1]);
    try std.testing.expectEqualSlices(i32, &.{ 1, 2, 3 }, room.floors);

    // An empty array is an empty slice; other element types work the same.
    const Mixed = struct { none: []const []const u8, big: []const i64, flags: []const bool, ratios: []const f64 };
    const mixed = (try queryOne(Mixed, a, "SELECT '{}'::text[] AS none, ARRAY[9000000000]::int8[] AS big, ARRAY[true, false] AS flags, ARRAY[0.5, 1.5]::float8[] AS ratios", .{})).?;
    try std.testing.expectEqual(@as(usize, 0), mixed.none.len);
    try std.testing.expectEqual(@as(i64, 9_000_000_000), mixed.big[0]);
    try std.testing.expectEqualSlices(bool, &.{ true, false }, mixed.flags);
    try std.testing.expectEqual(@as(f64, 1.5), mixed.ratios[1]);

    // NULL: the whole array into an optional field, one element into an optional element.
    const Maybe = struct { tags: ?[]const []const u8, marks: []const ?i32 };
    const maybe = (try queryOne(Maybe, a, "SELECT NULL::text[] AS tags, ARRAY[1, NULL, 3]::int4[] AS marks", .{})).?;
    try std.testing.expect(maybe.tags == null);
    try std.testing.expectEqual(@as(?i32, 1), maybe.marks[0]);
    try std.testing.expectEqual(@as(?i32, null), maybe.marks[1]);

    // What does not fit is an error, as for any other field.
    const Tags = struct { tags: []const []const u8 };
    try std.testing.expectError(error.UnexpectedNull, queryOne(struct { marks: []const i32 }, a, "SELECT ARRAY[1, NULL]::int4[] AS marks", .{}));
    try std.testing.expectError(error.TypeMismatch, queryOne(Tags, a, "SELECT ARRAY[ARRAY['a'], ARRAY['b']]::text[] AS tags", .{}));
    try std.testing.expectError(error.TypeMismatch, queryOne(Tags, a, "SELECT 'not an array'::text AS tags", .{}));

    // Many rows, and a real table with a filter on the array.
    try execRaw("CREATE TEMP TABLE spider_array_test (name text, features text[] NOT NULL DEFAULT '{}'); INSERT INTO spider_array_test VALUES ('Atlas', '{projector,whiteboard}'), ('Echo', '{}'), ('Birch', '{screen,whiteboard}')");
    defer execRaw("DROP TABLE IF EXISTS spider_array_test") catch {};
    const wanted = [_][]const u8{"whiteboard"};
    const rows = try query(Room2, a, "SELECT name, features FROM spider_array_test WHERE features @> $1 ORDER BY name", .{array([]const u8, &wanted)});
    try std.testing.expectEqual(@as(usize, 2), rows.len);
    try std.testing.expectEqualStrings("Atlas", rows[0].name);
    try std.testing.expectEqualStrings("whiteboard", rows[1].features[1]);
}

const Room2 = struct { name: []const u8, features: []const []const u8 };

test {
    _ = migrations;
    _ = @import("test_database.zig");
}

test "statement cache: a query run again on a connection reuses its statement" {
    try initTestDb(std.testing.allocator);
    defer deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const conn = try acquireConn();
    defer releaseConn(conn);

    const before = conn._prepared_statements.count();
    for (0..3) |i| {
        const n: i32 = @intCast(i);
        const rows = try queryOn(conn, struct { v: i32 }, a, "SELECT $1::int + 1 AS v", .{n});
        try std.testing.expectEqual(n + 1, rows[0].v);
    }
    try std.testing.expectEqual(before + 1, conn._prepared_statements.count());
    // A statement without parameters goes through the simple protocol.
    _ = try queryOn(conn, i32, a, "SELECT 7", .{});
    try std.testing.expectEqual(before + 1, conn._prepared_statements.count());
}

test "statement cache: a table changed under a cached statement is prepared again" {
    try initTestDb(std.testing.allocator);
    defer deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const conn = try acquireConn();
    defer releaseConn(conn);

    _ = try queryOn(conn, void, a, "DROP TABLE IF EXISTS spidertest_stmt", .{});
    _ = try queryOn(conn, void, a, "CREATE TABLE spidertest_stmt (id int, name text)", .{});
    defer _ = queryOn(conn, void, a, "DROP TABLE IF EXISTS spidertest_stmt", .{}) catch {};
    _ = try queryOn(conn, void, a, "INSERT INTO spidertest_stmt VALUES ($1, $2)", .{ @as(i32, 1), "a" });

    const Row = struct { id: i32, name: []const u8, extra: ?[]const u8 = null };
    const sql = "SELECT * FROM spidertest_stmt WHERE id = $1";
    try std.testing.expectEqual(@as(usize, 1), (try queryOn(conn, Row, a, sql, .{@as(i32, 1)})).len);

    // What a migration does: the cached plan's result type changes.
    _ = try queryOn(conn, void, a, "ALTER TABLE spidertest_stmt ADD COLUMN extra text DEFAULT 'x'", .{});
    const rows = try queryOn(conn, Row, a, sql, .{@as(i32, 1)});
    try std.testing.expectEqualStrings("x", rows[0].extra.?);

    // Inside a transaction Postgres aborts it: the error comes back, and the
    // next run outside prepares the statement again.
    _ = try queryOn(conn, void, a, "ALTER TABLE spidertest_stmt ADD COLUMN more int", .{});
    _ = try queryOn(conn, void, a, "BEGIN", .{});
    try std.testing.expectError(error.PG, queryOn(conn, Row, a, sql, .{@as(i32, 1)}));
    conn.rollback() catch {};
    try std.testing.expectEqual(@as(usize, 1), (try queryOn(conn, Row, a, sql, .{@as(i32, 1)})).len);
}

test "statement cache: a full cache makes room, and 0 turns it off" {
    try initTestDb(std.testing.allocator);
    defer deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const conn = try acquireConn();
    defer releaseConn(conn);

    const saved = statement_cache;
    defer statement_cache = saved;
    statement_cache = @intCast(conn._prepared_statements.count() + 2);
    _ = try queryOn(conn, i32, a, "SELECT $1::int + 10", .{@as(i32, 1)});
    _ = try queryOn(conn, i32, a, "SELECT $1::int + 20", .{@as(i32, 1)});
    try std.testing.expectEqual(@as(usize, statement_cache), conn._prepared_statements.count());
    try std.testing.expectEqual(@as(i32, 31), try queryOn(conn, i32, a, "SELECT $1::int + 30", .{@as(i32, 1)}));
    try std.testing.expectEqual(@as(usize, statement_cache), conn._prepared_statements.count());
    // The statements that made room can run again.
    try std.testing.expectEqual(@as(i32, 11), try queryOn(conn, i32, a, "SELECT $1::int + 10", .{@as(i32, 1)}));
    try std.testing.expectEqual(@as(i32, 21), try queryOn(conn, i32, a, "SELECT $1::int + 20", .{@as(i32, 1)}));

    statement_cache = 0;
    const kept = conn._prepared_statements.count();
    try std.testing.expectEqual(@as(i32, 41), try queryOn(conn, i32, a, "SELECT $1::int + 40", .{@as(i32, 1)}));
    try std.testing.expectEqual(kept, conn._prepared_statements.count());
}

test "statement cache: a query with an optional filter runs unnamed, planned for its values every time" {
    try initTestDb(std.testing.allocator);
    defer deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const conn = try acquireConn();
    defer releaseConn(conn);

    const before = conn._prepared_statements.count();
    for (0..8) |_| {
        const v = try queryOn(conn, i32, a, "SELECT count(*)::int FROM generate_series(1, 10) g WHERE ($1 = '' OR g::text = $1)", .{""});
        try std.testing.expectEqual(@as(i32, 10), v);
        const w = try queryOn(conn, i32, a, "SELECT count(*)::int FROM generate_series(1, 10) g WHERE ($1 = '' OR g::text = $1)", .{"3"});
        try std.testing.expectEqual(@as(i32, 1), w);
    }
    try std.testing.expectEqual(before, conn._prepared_statements.count());
    // The same statement without the optional filter is kept.
    _ = try queryOn(conn, i32, a, "SELECT count(*)::int FROM generate_series(1, 10) g WHERE g::text = $1", .{"3"});
    try std.testing.expectEqual(before + 1, conn._prepared_statements.count());
}

const Setting = struct { statement_timeout: []const u8 };

test "statement_timeout_ms: a query past it is canceled by Postgres (error.QueryCanceled)" {
    if (test_threaded == null) test_threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    try init(std.testing.allocator, test_threaded.?.io(), .{ .pool_size = 1, .statement_timeout_ms = 100 });
    defer deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try std.testing.expectError(error.QueryCanceled, query(void, a, "SELECT pg_sleep(1)", .{}));
    // The connection stays usable, with the same limit.
    try std.testing.expectEqualStrings("100ms", (try queryOne(Setting, a, "SHOW statement_timeout", .{})).?.statement_timeout);
}

test "statement_timeout_ms: 0 leaves Postgres's own (no limit)" {
    if (test_threaded == null) test_threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    try init(std.testing.allocator, test_threaded.?.io(), .{ .pool_size = 1, .statement_timeout_ms = 0 });
    defer deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings("0", (try queryOne(Setting, arena.allocator(), "SHOW statement_timeout", .{})).?.statement_timeout);
}

test "pool_timeout_ms: a caller that cannot get a connection in time gets error.QueueTimeout" {
    if (test_threaded == null) test_threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    try init(std.testing.allocator, test_threaded.?.io(), .{ .pool_size = 1, .pool_timeout_ms = 100 });
    defer deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var tx = try begin();
    defer tx.rollback();
    try std.testing.expectError(error.QueueTimeout, query(i32, arena.allocator(), "SELECT 1", .{}));
}
