"""Low-level FFI wrappers for the SQLite C library.

All sqlite3 handles (``sqlite3*`` and ``sqlite3_stmt*``) are stored as
``Int`` (pointer address).  Input C strings are passed as ``Int`` via
``unsafe_ptr() → Int`` cast.  Output C-string return values are received
as ``Pointer[UInt8, MutUnsafeUntrackedOrigin]`` and immediately copied
into owned ``String`` values via ``StringSpan``.

The library is loaded at runtime via ``OwnedDLHandle`` so Mojo's JIT
never needs to resolve SQLite symbols at compile time, eliminating the
``JIT session error: Symbols not found`` failure on Linux.  The handle is
opened, and every entry point resolved, **once per process** (``_FFI``
below): a ``dlopen``/``dlclose`` cycle of an already-resident library costs
around 450 microseconds on macOS, so opening one per ``Database`` — let alone
per ``Statement`` or ``Transaction``, as this binding used to — made the fixed
cost of preparing a query dwarf the query itself.

Do not call ``Sqlite3FFI`` methods from user code -- use ``db.mojo``.
"""

from std.ffi import _Global, OwnedDLHandle, RTLD, CStringSpan, c_char
from std.sys.info import CompilationTarget
from std.memory import Pointer

from ._dlopen import open_library


# -----------------------------------------------------------------------
# Result codes
# -----------------------------------------------------------------------

comptime SQLITE_OK = 0
comptime SQLITE_ROW = 100
comptime SQLITE_DONE = 101

# -----------------------------------------------------------------------
# Column type codes
# -----------------------------------------------------------------------

comptime SQLITE_INTEGER = 1
comptime SQLITE_FLOAT = 2
comptime SQLITE_TEXT = 3
comptime SQLITE_BLOB = 4
comptime SQLITE_NULL = 5


# -----------------------------------------------------------------------
# Internal helpers
# -----------------------------------------------------------------------


def _ptr_to_string(addr: Int) -> String:
    """Copy a C string at ``addr`` into an owned Mojo ``String``.

    Args:
        addr: Address of a null-terminated UTF-8 string returned by
              SQLite, as a raw ``Int`` (pointers are non-null by design
              in this Mojo version, so a nullable C return value must
              be carried as its address rather than as a pointer).
              A zero address returns an empty string.

    Returns:
        Owned ``String`` copy, or empty string for null addresses.
    """
    if addr == 0:
        return String("")
    var p = Pointer[c_char, MutUnsafeUntrackedOrigin](unsafe_from_address=addr)
    return String(StringSpan(unsafe_from_utf8=CStringSpan(unsafe_from_ptr=p)))


def _dl_sym[
    FT: TrivialRegisterPassable
](lib: OwnedDLHandle, name: String) raises -> FT:
    """Look up a C-ABI function symbol as a plain callable value.

    Replaces the ``lib.get_function[FT](name)`` idiom, whose return
    type (an origin-bound ``_DLCallable``) can no longer be invoked
    directly or stored across scopes.
    """
    var opt = lib.get_symbol[FT](name)
    if not opt:
        raise Error("sqlite: FFI symbol not found: " + name)
    var addr: Int = Int(opt.value())
    return Pointer(to=addr).unsafe_bitcast[FT]()[]


def _sqlite3_soname() -> String:
    """The platform's libsqlite3 file name, for `_dlopen.open_library`.

    Returns:
        ``libsqlite3.so.0`` on Linux, ``libsqlite3.dylib`` on macOS.
    """
    comptime if CompilationTarget.is_linux():
        return String("libsqlite3.so.0")
    else:
        return String("libsqlite3.dylib")


def _check(rc: Int32, msg: String) raises:
    """Raise if ``rc`` is not ``SQLITE_OK``.

    Args:
        rc:  Return code from a SQLite function.
        msg: Context message prepended to the error.

    Raises:
        Error: When ``rc != SQLITE_OK``.
    """
    if rc != SQLITE_OK:
        raise Error(msg + " (sqlite3 rc=" + String(Int(rc)) + ")")


# -----------------------------------------------------------------------
# Sqlite3FFI
# -----------------------------------------------------------------------


struct Sqlite3FFI(Movable):
    """Runtime-loaded SQLite FFI: ``dlopen`` + ``dlsym`` for all C entry-points.

    Loads ``libsqlite3`` at construction via ``OwnedDLHandle`` and resolves
    every function pointer once.  All opaque pointer arguments (``sqlite3*``,
    ``sqlite3_stmt*``) are represented as ``Int`` (64-bit on all supported
    platforms), matching the C ABI on x86-64 and arm64 without requiring
    ``Pointer`` type annotations.

    **Construct this exactly once per process** -- reach it through
    ``sqlite_ffi()``, which returns a borrow of the ``_Global`` instance.
    ``RTLD.NODELETE`` additionally makes ``dlclose`` a no-op, so the library
    image stays resident (and its VFS state, WAL locks and shared-memory
    mappings intact) for the process lifetime.

    Because ``_dl_sym`` copies each symbol's address out into a plain
    function value, calls do not borrow the handle; the handle only has to
    outlive them, which the ``_Global`` guarantees.

    Example::

        ref ffi = sqlite_ffi()
        var db = ffi.open(":memory:")
        ffi.exec(db, "CREATE TABLE t (x INTEGER)")
        _ = ffi.close(db)
    """

    var _lib: OwnedDLHandle

    # -- connection functions ------------------------------------------------
    var _fn_open: def(Int, Int) thin abi("C") -> Int32
    var _fn_close: def(Int) thin abi("C") -> Int32
    var _fn_changes: def(Int) thin abi("C") -> Int32
    var _fn_total_changes: def(Int) thin abi("C") -> Int32
    var _fn_last_rowid: def(Int) thin abi("C") -> Int
    var _fn_errmsg: def(Int) thin abi("C") -> Int
    var _fn_exec: def(Int, Int, Int, Int, Int) thin abi("C") -> Int32

    # -- prepared statement functions ----------------------------------------
    var _fn_prepare: def(Int, Int, Int32, Int, Int) thin abi("C") -> Int32
    var _fn_step: def(Int) thin abi("C") -> Int32
    var _fn_reset: def(Int) thin abi("C") -> Int32
    var _fn_finalize: def(Int) thin abi("C") -> Int32

    # -- parameter binding (1-based index) -----------------------------------
    var _fn_bind_int: def(Int, Int32, Int) thin abi("C") -> Int32
    var _fn_bind_double: def(Int, Int32, Float64) thin abi("C") -> Int32
    var _fn_bind_text: def(Int, Int32, Int, Int32, Int) thin abi("C") -> Int32
    var _fn_bind_null: def(Int, Int32) thin abi("C") -> Int32

    # -- column reading (0-based index) --------------------------------------
    var _fn_col_count: def(Int) thin abi("C") -> Int32
    var _fn_col_type: def(Int, Int32) thin abi("C") -> Int32
    var _fn_col_int64: def(Int, Int32) thin abi("C") -> Int
    var _fn_col_double: def(Int, Int32) thin abi("C") -> Float64
    var _fn_col_text: def(Int, Int32) thin abi("C") -> Int

    def __init__(out self, lib_path: String = "") raises:
        """Load ``libsqlite3`` and resolve all function pointers.

        Args:
            lib_path: Explicit path to the library.  If empty, the soname is
                      looked up by ``_dlopen.open_library``:
                      ``$CONDA_PREFIX/lib``, next to the executable and in
                      its ``../lib``, then the dynamic linker's search path
                      (the build environment's lib via the binary's rpath,
                      then the system), so it works with or without
                      ``$CONDA_PREFIX``.

        Raises:
            Error: If the library cannot be opened (the message names every
                place searched and says to set ``CONDA_PREFIX``) or a symbol
                is missing.
        """
        # RTLD.NODELETE: dlclose() becomes a no-op for this handle.
        # Without it, each Database destruction calls dlclose() which on
        # some platforms fully unloads libsqlite3, wiping all VFS state,
        # WAL locks, and shared-memory mappings.  This causes "no such
        # table" and SQLITE_CANTOPEN errors on subsequent open() calls.
        # The library stays resident until process exit regardless.
        comptime FLAGS = RTLD.NOW | RTLD.GLOBAL | RTLD.NODELETE
        if lib_path:
            self._lib = OwnedDLHandle(lib_path, FLAGS)
        else:
            self._lib = open_library("sqlite.mojo", _sqlite3_soname(), FLAGS)

        self._fn_open = _dl_sym[def(Int, Int) thin abi("C") -> Int32](
            self._lib, "sqlite3_open"
        )
        self._fn_close = _dl_sym[def(Int) thin abi("C") -> Int32](
            self._lib, "sqlite3_close"
        )
        self._fn_errmsg = _dl_sym[def(Int) thin abi("C") -> Int](
            self._lib, "sqlite3_errmsg"
        )
        self._fn_exec = _dl_sym[
            def(Int, Int, Int, Int, Int) thin abi("C") -> Int32
        ](self._lib, "sqlite3_exec")
        self._fn_prepare = _dl_sym[
            def(Int, Int, Int32, Int, Int) thin abi("C") -> Int32
        ](self._lib, "sqlite3_prepare_v2")
        self._fn_step = _dl_sym[def(Int) thin abi("C") -> Int32](
            self._lib, "sqlite3_step"
        )
        self._fn_reset = _dl_sym[def(Int) thin abi("C") -> Int32](
            self._lib, "sqlite3_reset"
        )
        self._fn_finalize = _dl_sym[def(Int) thin abi("C") -> Int32](
            self._lib, "sqlite3_finalize"
        )
        self._fn_bind_int = _dl_sym[
            def(Int, Int32, Int) thin abi("C") -> Int32
        ](self._lib, "sqlite3_bind_int64")
        self._fn_bind_double = _dl_sym[
            def(Int, Int32, Float64) thin abi("C") -> Int32
        ](self._lib, "sqlite3_bind_double")
        self._fn_bind_text = _dl_sym[
            def(Int, Int32, Int, Int32, Int) thin abi("C") -> Int32
        ](self._lib, "sqlite3_bind_text")
        self._fn_bind_null = _dl_sym[def(Int, Int32) thin abi("C") -> Int32](
            self._lib, "sqlite3_bind_null"
        )
        self._fn_changes = _dl_sym[def(Int) thin abi("C") -> Int32](
            self._lib, "sqlite3_changes"
        )
        self._fn_total_changes = _dl_sym[def(Int) thin abi("C") -> Int32](
            self._lib, "sqlite3_total_changes"
        )
        self._fn_last_rowid = _dl_sym[def(Int) thin abi("C") -> Int](
            self._lib, "sqlite3_last_insert_rowid"
        )
        self._fn_col_count = _dl_sym[def(Int) thin abi("C") -> Int32](
            self._lib, "sqlite3_column_count"
        )
        self._fn_col_type = _dl_sym[def(Int, Int32) thin abi("C") -> Int32](
            self._lib, "sqlite3_column_type"
        )
        self._fn_col_int64 = _dl_sym[def(Int, Int32) thin abi("C") -> Int](
            self._lib, "sqlite3_column_int64"
        )
        self._fn_col_double = _dl_sym[def(Int, Int32) thin abi("C") -> Float64](
            self._lib, "sqlite3_column_double"
        )
        self._fn_col_text = _dl_sym[def(Int, Int32) thin abi("C") -> Int](
            self._lib, "sqlite3_column_text"
        )

    # -- connection ----------------------------------------------------------

    def open(self, filename: String) raises -> Int:
        """Open or create a SQLite database file.

        Uses a ``List[Int]`` as the output buffer for the ``sqlite3**``
        argument (same pattern as simdjson FFI for output pointer args).

        Passes an explicit null-terminated copy of ``filename`` (same
        pattern as ``exec``) to avoid the Mojo ``String`` quirk where
        reused heap buffers may contain stale bytes after the logical
        string end.

        Args:
            filename: File path or ``:memory:`` for an in-memory database.

        Returns:
            ``sqlite3`` connection handle as ``Int``.

        Raises:
            Error: If ``sqlite3_open`` returns a non-zero code.
        """
        var n = filename.byte_length()
        var src = filename.unsafe_ptr()
        var buf = List[UInt8](capacity=n + 1)
        for i in range(n):
            buf.append(src[unsafe_offset=i])
        buf.append(0)  # explicit null terminator
        var db_out = List[Int](capacity=1)
        db_out.append(0)
        var rc = self._fn_open(
            Int(buf.unsafe_ptr()),
            Int(db_out.unsafe_ptr()),
        )
        _ = buf^  # keep buf alive past the FFI call
        if Int(rc) != SQLITE_OK:
            raise Error(
                "sqlite3_open('"
                + filename
                + "') failed (sqlite3 rc="
                + String(Int(rc))
                + ")"
            )
        return db_out[0]

    def close(self, db: Int) abi("C") -> Int32:
        """Close the database connection.

        Args:
            db: ``sqlite3`` handle.

        Returns:
            SQLite result code.
        """
        return self._fn_close(db)

    def errmsg(self, db: Int) abi("C") -> String:
        """Return the most recent error message for the connection.

        Args:
            db: ``sqlite3`` handle.

        Returns:
            Human-readable error string (empty if ``db`` is 0).
        """
        if db == 0:
            return String("")
        return _ptr_to_string(self._fn_errmsg(db))

    def exec(self, db: Int, sql: String) raises:
        """Execute one or more SQL statements with no result rows.

        ``sqlite3_exec`` reads until a null byte, so we build an explicit
        ``List[UInt8]`` copy of *sql* and append a ``0`` byte before calling
        into C.  ``String.unsafe_ptr()`` returns a read-only pointer in this
        Mojo version, so we cannot patch the null byte in-place.  The copy
        eliminates the Mojo ``String`` quirk where reused heap buffers may
        contain stale bytes after the logical string end.

        Args:
            db:  ``sqlite3`` handle.
            sql: Semicolon-separated SQL text (DDL, DML, PRAGMA, etc.).

        Raises:
            Error: If ``sqlite3_exec`` returns a non-zero code.
        """
        var n = sql.byte_length()
        var src = sql.unsafe_ptr()
        var buf = List[UInt8](capacity=n + 1)
        for i in range(n):
            buf.append(src[unsafe_offset=i])
        buf.append(0)  # explicit null terminator
        var rc = self._fn_exec(
            db, Int(buf.unsafe_ptr()), Int(0), Int(0), Int(0)
        )
        _ = buf^  # keep buf alive past the FFI call
        if rc != SQLITE_OK:
            var db_err = self.errmsg(db)
            raise Error(
                "sqlite3_exec failed: "
                + sql
                + " -- "
                + db_err
                + " (sqlite3 rc="
                + String(Int(rc))
                + ")"
            )

    # -- prepared statements -------------------------------------------------

    def prepare_v2(self, db: Int, sql: String) raises -> Int:
        """Compile SQL text into a prepared statement.

        Uses a ``List[Int]`` as the output buffer for the ``sqlite3_stmt**``
        argument.

        Passes ``len(sql)`` as the explicit byte count to
        ``sqlite3_prepare_v2`` (instead of ``-1``) so SQLite never reads
        beyond the valid bytes.  This avoids a Mojo ``String`` quirk where
        reused heap buffers may contain stale bytes after the logical
        string end, which with ``nByte = -1`` causes spurious parse errors
        (e.g. ``near "NTEGER": syntax error``).

        Args:
            db:  ``sqlite3`` handle.
            sql: A single SQL statement (without trailing semicolon).

        Returns:
            ``sqlite3_stmt`` handle as ``Int``.

        Raises:
            Error: If compilation fails.
        """
        var s = sql
        var sql_len = Int32(s.byte_length())
        var stmt_out = List[Int](capacity=1)
        stmt_out.append(0)
        var rc = self._fn_prepare(
            db,
            Int(s.unsafe_ptr()),
            sql_len,  # explicit byte count — do not use -1
            Int(stmt_out.unsafe_ptr()),
            Int(0),
        )
        _ = s^  # keep s alive until after the FFI call
        if Int(rc) != SQLITE_OK:
            var db_err = self.errmsg(db)
            raise Error(
                "sqlite3_prepare_v2 failed: "
                + sql
                + " -- "
                + db_err
                + " (sqlite3 rc="
                + String(Int(rc))
                + ")"
            )
        return stmt_out[0]

    def step(self, stmt: Int) abi("C") -> Int32:
        """Advance a prepared statement by one step.

        Args:
            stmt: ``sqlite3_stmt`` handle.

        Returns:
            ``SQLITE_ROW``, ``SQLITE_DONE``, or an error code.
        """
        return self._fn_step(stmt)

    def reset(self, stmt: Int) abi("C") -> Int32:
        """Reset a prepared statement for re-execution.

        Args:
            stmt: ``sqlite3_stmt`` handle.

        Returns:
            SQLite result code.
        """
        return self._fn_reset(stmt)

    def finalize(self, stmt: Int):
        """Destroy a prepared statement and free its resources.

        Args:
            stmt: ``sqlite3_stmt`` handle.
        """
        _ = self._fn_finalize(stmt)

    # -- parameter binding ---------------------------------------------------

    def bind_int(self, stmt: Int, idx: Int, val: Int) raises:
        """Bind an integer value to a statement parameter (1-based index).

        Wraps ``sqlite3_bind_int64``.

        Args:
            stmt: ``sqlite3_stmt`` handle.
            idx:  Parameter index (1-based).
            val:  Integer value.

        Raises:
            Error: On binding failure.
        """
        var rc = self._fn_bind_int(stmt, Int32(idx), val)
        _check(rc, "sqlite3_bind_int64 (idx=" + String(idx) + ") failed")

    def bind_double(self, stmt: Int, idx: Int, val: Float64) raises:
        """Bind a floating-point value to a statement parameter.

        Args:
            stmt: ``sqlite3_stmt`` handle.
            idx:  Parameter index (1-based).
            val:  Float64 value.

        Raises:
            Error: On binding failure.
        """
        var rc = self._fn_bind_double(stmt, Int32(idx), val)
        _check(rc, "sqlite3_bind_double (idx=" + String(idx) + ") failed")

    def bind_text(self, stmt: Int, idx: Int, val: String) raises:
        """Bind a text value to a statement parameter (SQLITE_TRANSIENT copy).

        Passes the explicit byte length (``len(v)``) to ``sqlite3_bind_text``
        instead of ``-1`` to avoid the Mojo ``String`` null-termination quirk
        where reused buffers may contain stale bytes after the logical end.

        Args:
            stmt: ``sqlite3_stmt`` handle.
            idx:  Parameter index (1-based).
            val:  String value (copied by SQLite).

        Raises:
            Error: On binding failure.
        """
        var v = val
        var v_len = Int32(v.byte_length())
        # SQLITE_TRANSIENT = -1: SQLite copies the string immediately.
        var rc = self._fn_bind_text(
            stmt, Int32(idx), Int(v.unsafe_ptr()), v_len, Int(-1)
        )
        _ = v^  # keep v alive past the FFI call
        _check(rc, "sqlite3_bind_text (idx=" + String(idx) + ") failed")

    def bind_null(self, stmt: Int, idx: Int) raises:
        """Bind SQL NULL to a statement parameter.

        Args:
            stmt: ``sqlite3_stmt`` handle.
            idx:  Parameter index (1-based).

        Raises:
            Error: On binding failure.
        """
        var rc = self._fn_bind_null(stmt, Int32(idx))
        _check(rc, "sqlite3_bind_null (idx=" + String(idx) + ") failed")

    # -- column reading ------------------------------------------------------

    def column_count(self, stmt: Int) abi("C") -> Int:
        """Return the number of columns in the current result row.

        Args:
            stmt: ``sqlite3_stmt`` handle.

        Returns:
            Column count.
        """
        return Int(self._fn_col_count(stmt))

    def changes(self, db: Int) abi("C") -> Int:
        """Return the rows inserted, updated or deleted by the most recent statement.

        Args:
            db: ``sqlite3`` handle.

        Returns:
            Row count from ``sqlite3_changes``. Statements that modify nothing
            report 0, which is how a guarded ``UPDATE ... WHERE`` reports that
            it lost a race.
        """
        return Int(self._fn_changes(db))

    def total_changes(self, db: Int) abi("C") -> Int:
        """Return rows changed by all statements since the connection opened.

        Args:
            db: ``sqlite3`` handle.

        Returns:
            Cumulative row count from ``sqlite3_total_changes``.
        """
        return Int(self._fn_total_changes(db))

    def last_insert_rowid(self, db: Int) abi("C") -> Int:
        """Return the rowid of the most recent successful INSERT.

        Args:
            db: ``sqlite3`` handle.

        Returns:
            Rowid from ``sqlite3_last_insert_rowid``; 0 if no row has been
            inserted on this connection.
        """
        return Int(self._fn_last_rowid(db))

    def column_type(self, stmt: Int, col: Int) abi("C") -> Int:
        """Return the SQLite type code of a column value (0-based index).

        Args:
            stmt: ``sqlite3_stmt`` handle.
            col:  Column index (0-based).

        Returns:
            One of ``SQLITE_INTEGER``, ``SQLITE_FLOAT``, ``SQLITE_TEXT``,
            ``SQLITE_BLOB``, or ``SQLITE_NULL``.
        """
        return Int(self._fn_col_type(stmt, Int32(col)))

    def column_int(self, stmt: Int, col: Int) abi("C") -> Int:
        """Read an integer column value (0-based index).

        Args:
            stmt: ``sqlite3_stmt`` handle.
            col:  Column index (0-based).

        Returns:
            Integer value (via ``sqlite3_column_int64``).
        """
        return self._fn_col_int64(stmt, Int32(col))

    def column_double(self, stmt: Int, col: Int) abi("C") -> Float64:
        """Read a floating-point column value (0-based index).

        Args:
            stmt: ``sqlite3_stmt`` handle.
            col:  Column index (0-based).

        Returns:
            Float64 value.
        """
        return self._fn_col_double(stmt, Int32(col))

    def column_text(self, stmt: Int, col: Int) abi("C") -> String:
        """Read a text column value (0-based index).

        Args:
            stmt: ``sqlite3_stmt`` handle.
            col:  Column index (0-based).

        Returns:
            A copy of the column text as an owned ``String``, or an empty
            string for SQL NULL.
        """
        return _ptr_to_string(self._fn_col_text(stmt, Int32(col)))


# -----------------------------------------------------------------------
# Process-wide instance
# -----------------------------------------------------------------------


struct _Loaded(Movable):
    """The process-wide ``Sqlite3FFI``, or why libsqlite3 couldn't be loaded."""

    var ffi: Optional[Sqlite3FFI]
    var error: String

    def __init__(out self):
        try:
            self.ffi = Sqlite3FFI()
            self.error = String("")
        except e:
            self.ffi = None
            self.error = String(e)


def _open_ffi() -> _Loaded:
    """``dlopen`` libsqlite3 and resolve every symbol, once, per process.  A
    failure is kept and raised by ``sqlite_ffi()`` on every use, never an
    abort."""
    return _Loaded()


comptime _FFI = _Global["sqlite_mojo_libsqlite3", _open_ffi]
"""The loaded library and its resolved entry points, initialised on first use.

``_Global`` initialises exactly once even under concurrent first use, and the
value is never destroyed, so the ``OwnedDLHandle`` it owns is never
``dlclose``d.  Every ``Database``, ``Statement`` and ``Transaction`` borrows
this one instance instead of opening its own -- opening one per object made a
``db.prepare(...)`` cost a full ``dlopen``/``dlclose`` cycle (~450 microseconds
on macOS) plus eighteen ``dlsym`` lookups, orders of magnitude more than
compiling the SQL it was there to compile.
"""


def sqlite_ffi() raises -> ref[MutUnsafeUntrackedOrigin] Sqlite3FFI:
    """The process-wide FFI table, borrowed.  Never destroy the referent.

    Raises:
        Error: If libsqlite3 can't be loaded (see ``Sqlite3FFI.__init__``).
    """
    ref loaded = _FFI.get_or_create_ptr()[]
    if not loaded.ffi:
        raise Error(loaded.error)
    return loaded.ffi.unsafe_value()
