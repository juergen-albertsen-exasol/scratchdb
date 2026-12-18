//! TLS of `scratchdb serve` and of the CLI client (change tls-serve): the
//! certificate and key the server speaks TLS with, checked when it starts
//! (design D4), and the handshakes over a connection's reader and writer
//! (design D2, D6, D7), through the library `tls.zig` (design D1).
//!
//! The library's own loaders are not used on files as they come: its key
//! parser copies an EC key into a fixed array without checking its length,
//! and std's certificate bundle drops expired certificates and repeated
//! subjects. So `load` checks the key's structure first and builds the
//! bundle with no clock, keeping the chain as the file gives it.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Certificate = std.crypto.Certificate;
const der = Certificate.der;
pub const lib = @import("tls");
const types = @import("../types.zig");

/// The largest certificate chain, in bytes of DER: the library sends the
/// Certificate message as one record of at most 16 KiB (design D4).
pub const max_chain_bytes = 16_000;
/// A certificate or key file larger than this is refused unread.
const max_file_bytes = 1 << 20;
/// A key's DER, at most (an RSA 4096 key is about 2,400 bytes; the
/// library decodes into a buffer of 4,096).
const max_key_der = 4096;

/// The ALPN protocol of gRPC.
pub const alpn: []const []const u8 = &.{"h2"};

/// A certificate chain and its private key, checked (design D4).
pub const Pair = struct {
    inner: lib.config.CertKeyPair,
    /// The first certificate's validity, seconds since 1970.
    not_before: u64,
    not_after: u64,

    pub fn deinit(p: *Pair, gpa: Allocator) void {
        p.inner.deinit(gpa);
    }

    /// The warning `serve` writes for a certificate outside its validity
    /// at `now_sec`, or null.
    pub fn warning(p: *const Pair, now_sec: i64, buf: []u8) ?[]const u8 {
        if (now_sec > p.not_after) {
            var date: [10]u8 = undefined;
            return std.fmt.bufPrint(buf, "warning: the TLS certificate expired on {s}; clients will refuse it", .{formatDate(p.not_after, &date)}) catch null;
        }
        if (now_sec < p.not_before) {
            var date: [10]u8 = undefined;
            return std.fmt.bufPrint(buf, "warning: the TLS certificate is not valid before {s}; clients will refuse it", .{formatDate(p.not_before, &date)}) catch null;
        }
        return null;
    }
};

/// `YYYY-MM-DD` of seconds since 1970.
fn formatDate(seconds: u64, buf: *[10]u8) []const u8 {
    const epoch: std.time.epoch.EpochSeconds = .{ .secs = seconds };
    const day = epoch.getEpochDay().calculateYearDay();
    const md = day.calculateMonthDay();
    return std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2}", .{ day.year, md.month.numeric(), md.day_index + 1 }) catch buf[0..0];
}

/// Reads and checks the certificate chain at `cert_path` and the private
/// key at `key_path` (design D4); failures are `io` errors in `d` naming
/// the path.
pub fn load(gpa: Allocator, io: Io, cert_path: []const u8, key_path: []const u8, d: *types.Diagnostic) error{ Sql, OutOfMemory }!Pair {
    const cert_text = try readFile(gpa, io, cert_path, d);
    defer gpa.free(cert_text);
    const key_text = try readFile(gpa, io, key_path, d);
    defer gpa.free(key_text);

    var bundle = try readChain(gpa, cert_text, cert_path, d);
    errdefer bundle.deinit(gpa);
    const first = Certificate.parse(.{ .buffer = bundle.bytes.items, .index = 0 }) catch
        return d.fail(.io, "{s}: the certificate cannot be parsed", .{cert_path});

    const key_block = try findKey(key_text, key_path, d);
    try checkKey(gpa, key_block, key_path, d);
    // `checkKey` made sure the library's parser reads this block safely.
    var empty = lib.config.CertKeyPair.fromSlice(gpa, io, "", key_block) catch
        return d.fail(.io, "{s}: the key cannot be read", .{key_path});
    empty.bundle.deinit(gpa);
    var pair: Pair = .{
        .inner = .{ .bundle = bundle, .key = empty.key, .ecdsa_key_pair = empty.ecdsa_key_pair },
        .not_before = first.validity.not_before,
        .not_after = first.validity.not_after,
    };
    try checkMatch(&pair, first, key_path, d);
    return pair;
}

fn readFile(gpa: Allocator, io: Io, path: []const u8, d: *types.Diagnostic) error{ Sql, OutOfMemory }![]u8 {
    return Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(max_file_bytes)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.FileNotFound => return d.fail(.io, "{s}: no such file", .{path}),
        error.StreamTooLong => return d.fail(.io, "{s}: larger than 1 MiB: not a certificate or key", .{path}),
        else => return d.fail(.io, "{s}: cannot be read: {s}", .{ path, @errorName(err) }),
    };
}

/// The PEM `CERTIFICATE` blocks of `text` as a bundle in file order, with
/// no clock (std's `addCerts*` drop expired certificates).
fn readChain(gpa: Allocator, text: []const u8, path: []const u8, d: *types.Diagnostic) error{ Sql, OutOfMemory }!Certificate.Bundle {
    const begin = "-----BEGIN CERTIFICATE-----";
    const end = "-----END CERTIFICATE-----";
    var bundle: Certificate.Bundle = .empty;
    errdefer bundle.deinit(gpa);
    var at: usize = 0;
    while (std.mem.indexOfPos(u8, text, at, begin)) |b| {
        const start = b + begin.len;
        const stop = std.mem.indexOfPos(u8, text, start, end) orelse
            return d.fail(.io, "{s}: a certificate without its END line", .{path});
        at = stop + end.len;
        const decoded = try decodeBase64(gpa, text[start..stop]) orelse
            return d.fail(.io, "{s}: a certificate that is not valid base64", .{path});
        defer gpa.free(decoded);
        const offset: u32 = @intCast(bundle.bytes.items.len);
        if (offset + decoded.len > max_chain_bytes)
            return d.failHint(.io, "{s}: the certificate chain is longer than {d} bytes", .{ path, max_chain_bytes }, "send fewer intermediate certificates; the chain must fit in one TLS record", .{});
        try bundle.bytes.appendSlice(gpa, decoded);
        bundle.parseCert(gpa, offset, 0) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return d.fail(.io, "{s}: a certificate that cannot be parsed ({s})", .{ path, @errorName(err) }),
        };
        if (bundle.bytes.items.len == offset)
            return d.fail(.io, "{s}: a certificate that cannot be used (unknown algorithm, or a repeated subject)", .{path});
    }
    if (bundle.bytes.items.len == 0) {
        const hint = "the certificate file holds PEM blocks starting with -----BEGIN CERTIFICATE-----";
        if (std.mem.indexOf(u8, text, "PRIVATE KEY-----") != null)
            return d.failHint(.io, "{s}: holds a private key, not a certificate", .{path}, hint, .{});
        return d.failHint(.io, "{s}: no PEM certificate found", .{path}, hint, .{});
    }
    return bundle;
}

/// `null` when `encoded` is not base64 (whitespace ignored).
fn decodeBase64(gpa: Allocator, encoded: []const u8) Allocator.Error!?[]u8 {
    const decoder = std.base64.standard.decoderWithIgnore(" \t\r\n");
    const trimmed = std.mem.trim(u8, encoded, " \t\r\n");
    const buf = try gpa.alloc(u8, trimmed.len / 4 * 3 + 3);
    errdefer gpa.free(buf);
    const n = decoder.decode(buf, trimmed) catch {
        gpa.free(buf);
        return null;
    };
    return try gpa.realloc(buf, n);
}

/// The PEM block of the private key in `text`, refusing the forms the
/// library cannot read with messages that say so.
fn findKey(text: []const u8, path: []const u8, d: *types.Diagnostic) error{ Sql, OutOfMemory }![]const u8 {
    if (block(text, "PRIVATE KEY")) |b| return b;
    if (block(text, "EC PRIVATE KEY")) |b| return b;
    if (std.mem.indexOf(u8, text, "-----BEGIN RSA PRIVATE KEY-----") != null)
        return d.failHint(.io, "{s}: an RSA key in PKCS #1 form is not supported", .{path}, "convert it to PKCS #8: openssl pkcs8 -topk8 -nocrypt -in {s} -out key.pem", .{path});
    if (std.mem.indexOf(u8, text, "-----BEGIN ENCRYPTED PRIVATE KEY-----") != null)
        return d.failHint(.io, "{s}: the key is encrypted", .{path}, "give an unencrypted key: openssl pkcs8 -topk8 -nocrypt -in {s} -out key.pem", .{path});
    if (std.mem.indexOf(u8, text, "-----BEGIN CERTIFICATE-----") != null)
        return d.fail(.io, "{s}: holds a certificate, not a private key", .{path});
    return d.fail(.io, "{s}: no PEM private key found", .{path});
}

/// `-----BEGIN <label>-----` ... `-----END <label>-----` of `text`.
fn block(text: []const u8, comptime label: []const u8) ?[]const u8 {
    const begin = "-----BEGIN " ++ label ++ "-----";
    const end = "-----END " ++ label ++ "-----";
    const b = std.mem.indexOf(u8, text, begin) orelse return null;
    const e = std.mem.indexOfPos(u8, text, b + begin.len, end) orelse return null;
    return text[b .. e + end.len];
}

/// Checks the structure of the key in `pem` as far as the library's
/// parser relies on it, and that it is a kind the server signs with.
fn checkKey(gpa: Allocator, pem: []const u8, path: []const u8, d: *types.Diagnostic) error{ Sql, OutOfMemory }!void {
    const sec1 = std.mem.startsWith(u8, pem, "-----BEGIN EC");
    const label_len = if (sec1) "-----BEGIN EC PRIVATE KEY-----".len else "-----BEGIN PRIVATE KEY-----".len;
    const end_len = if (sec1) "-----END EC PRIVATE KEY-----".len else "-----END PRIVATE KEY-----".len;
    const bytes = try decodeBase64(gpa, pem[label_len .. pem.len - end_len]) orelse
        return d.fail(.io, "{s}: the key is not valid base64", .{path});
    defer gpa.free(bytes);
    if (bytes.len > max_key_der) return d.fail(.io, "{s}: the key is too large (RSA keys up to 4096 bits)", .{path});
    const kind = (if (sec1) sec1Kind(bytes) else pkcs8Kind(bytes)) catch
        return d.fail(.io, "{s}: the key cannot be parsed", .{path});
    switch (kind) {
        .rsa, .ed25519, .p256, .p384 => {},
        .p521 => return d.failHint(.io, "{s}: P-521 keys are not supported", .{path}, "use a P-256, P-384, RSA or Ed25519 key", .{}),
        .other => return d.failHint(.io, "{s}: unsupported key algorithm", .{path}, "use a P-256, P-384, RSA or Ed25519 key", .{}),
    }
}

const KeyKind = enum { rsa, ed25519, p256, p384, p521, other };

fn element(bytes: []const u8, index: u32) !der.Element {
    if (index >= bytes.len) return error.Truncated;
    return der.Element.parse(bytes, index);
}

/// PKCS #8 `PrivateKeyInfo`: version, algorithm, key (walked as the
/// library's `parseDer` walks it).
fn pkcs8Kind(bytes: []const u8) !KeyKind {
    const info = try element(bytes, 0);
    const version = try element(bytes, info.slice.start);
    const algo_seq = try element(bytes, version.slice.end);
    const algo = try element(bytes, algo_seq.slice.start);
    const category = Certificate.parseAlgorithmCategory(bytes, algo) catch return .other;
    const key_str = try element(bytes, algo_seq.slice.end);
    switch (category) {
        .rsaEncryption => {
            const seq = try element(bytes, key_str.slice.start);
            const v = try element(bytes, seq.slice.start);
            const modulus = try element(bytes, v.slice.end);
            const public_exponent = try element(bytes, modulus.slice.end);
            _ = try element(bytes, public_exponent.slice.end);
            return .rsa;
        },
        .X9_62_id_ecPublicKey => {
            const seq = try element(bytes, key_str.slice.start);
            const v = try element(bytes, seq.slice.start);
            const key = try element(bytes, v.slice.end);
            const param = try element(bytes, algo.slice.end);
            const curve = Certificate.parseNamedCurve(bytes, param) catch return .other;
            return ecKind(curve, key);
        },
        .curveEd25519 => return .ed25519,
        .rsassa_pss => return .other,
    }
}

/// SEC 1 `ECPrivateKey`: version, key, `[0]` parameters with the curve.
fn sec1Kind(bytes: []const u8) !KeyKind {
    const seq = try element(bytes, 0);
    const version = try element(bytes, seq.slice.start);
    const key = try element(bytes, version.slice.end);
    const params = try element(bytes, key.slice.end);
    const curve_elem = try element(bytes, params.slice.start);
    const curve = Certificate.parseNamedCurve(bytes, curve_elem) catch return .other;
    return ecKind(curve, key);
}

/// The curve of an EC key whose secret has exactly the curve's length.
fn ecKind(curve: Certificate.NamedCurve, key: der.Element) !KeyKind {
    const len = key.slice.end - key.slice.start;
    const kind: KeyKind, const want: u32 = switch (curve) {
        .X9_62_prime256v1 => .{ .p256, 32 },
        .secp384r1 => .{ .p384, 48 },
        .secp521r1 => .{ .p521, 66 },
    };
    if (len != want) return error.BadLength;
    return kind;
}

/// The key's public part must be the first certificate's public key.
fn checkMatch(p: *const Pair, first: Certificate.Parsed, key_path: []const u8, d: *types.Diagnostic) error{ Sql, OutOfMemory }!void {
    const cert_key = first.pubKey();
    const same = switch (p.inner.key.signature_scheme) {
        .ecdsa_secp256r1_sha256 => sameEc(std.crypto.sign.ecdsa.EcdsaP256Sha256, p.inner.ecdsa_key_pair.?.ecdsa_secp256r1_sha256.public_key, first, cert_key),
        .ecdsa_secp384r1_sha384 => sameEc(std.crypto.sign.ecdsa.EcdsaP384Sha384, p.inner.ecdsa_key_pair.?.ecdsa_secp384r1_sha384.public_key, first, cert_key),
        .ed25519 => first.pub_key_algo == .curveEd25519 and std.mem.eql(u8, cert_key, &p.inner.key.key.ed25519.public_key.bytes),
        .rsa_pss_rsae_sha256, .rsa_pss_rsae_sha384, .rsa_pss_rsae_sha512 => sameRsa(p, first, cert_key),
        else => false,
    };
    if (!same) return d.failHint(.io, "{s}: the key does not match the certificate", .{key_path}, "give the key the certificate was issued for", .{});
}

fn sameEc(comptime Ecdsa: type, public: Ecdsa.PublicKey, first: Certificate.Parsed, cert_key: []const u8) bool {
    if (first.pub_key_algo != .X9_62_id_ecPublicKey) return false;
    const theirs = Ecdsa.PublicKey.fromSec1(cert_key) catch return false;
    return std.mem.eql(u8, &theirs.toUncompressedSec1(), &public.toUncompressedSec1());
}

fn sameRsa(p: *const Pair, first: Certificate.Parsed, cert_key: []const u8) bool {
    if (first.pub_key_algo != .rsaEncryption) return false;
    const theirs = Certificate.rsa.PublicKey.parseDer(cert_key) catch return false;
    const modulus = p.inner.key.key.rsa.public.modulus;
    var buf: [max_key_der]u8 = undefined;
    const n = (modulus.bits() + 7) / 8;
    if (n > buf.len) return false;
    modulus.toBytes(buf[0..n], .big) catch return false;
    return std.mem.eql(u8, buf[0..n], theirs.modulus);
}

/// A random source for one handshake, seeded from the operating system's
/// secure source (design D6).
pub const Random = struct {
    csprng: std.Random.DefaultCsprng,

    pub fn init(io: Io) Io.RandomSecureError!Random {
        var seed: [std.Random.DefaultCsprng.secret_seed_length]u8 = undefined;
        try io.randomSecure(&seed);
        return .{ .csprng = .init(seed) };
    }

    pub fn random(r: *Random) std.Random {
        return r.csprng.random();
    }
};

/// The server side of a handshake over `input`/`output` (design D2).
/// `input`'s buffer holds at least `lib.input_buffer_len` bytes.
pub fn accept(io: Io, input: *Io.Reader, output: *Io.Writer, pair: *Pair) !lib.Connection {
    // A client that speaks no TLS (the HTTP/2 preface `PRI * ...`) would
    // be read as a record header with a large length, and the handshake
    // would wait for bytes that never come: close unless the first bytes
    // start a handshake record (content type 22, version 3.x).
    const head = try input.peek(3);
    if (head[0] != 22 or head[1] != 3) return error.NotTls;
    var rng = try Random.init(io);
    return lib.server(input, output, .{
        .rng = rng.random(),
        .auth = &pair.inner,
        .alpn_protocols = alpn,
        .now = Io.Clock.real.now(io),
    });
}

test "load: the server pairs" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    for ([_][2][]const u8{
        .{ "testdata/tls/server-ec.pem", "testdata/tls/server-ec.key" },
        .{ "testdata/tls/server-rsa.pem", "testdata/tls/server-rsa.key" },
        .{ "testdata/tls/server-ed25519.pem", "testdata/tls/server-ed25519.key" },
        .{ "testdata/tls/server-chain.pem", "testdata/tls/server-chain.key" },
        .{ "testdata/tls/expired.pem", "testdata/tls/expired.key" },
    }) |files| {
        var d: types.Diagnostic = .{ .arena = arena.allocator() };
        var pair = load(gpa, std.testing.io, files[0], files[1], &d) catch |err| {
            std.debug.print("{s}: {s}\n", .{ files[0], d.message });
            return err;
        };
        pair.deinit(gpa);
    }
}

test "load: the chain keeps both certificates" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var d: types.Diagnostic = .{ .arena = arena.allocator() };
    var pair = try load(gpa, std.testing.io, "testdata/tls/server-chain.pem", "testdata/tls/server-chain.key", &d);
    defer pair.deinit(gpa);
    try std.testing.expectEqual(@as(u32, 2), pair.inner.bundle.map.count());
}

fn expectLoadError(cert: []const u8, key: []const u8, parts: []const []const u8) !void {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var d: types.Diagnostic = .{ .arena = arena.allocator() };
    if (load(gpa, std.testing.io, cert, key, &d)) |pair| {
        var p = pair;
        p.deinit(gpa);
        return error.TestUnexpectedSuccess;
    } else |err| try std.testing.expectEqual(error.Sql, err);
    try std.testing.expectEqual(types.Category.io, d.category);
    const text = try std.fmt.allocPrint(arena.allocator(), "{s} {s}", .{ d.message, d.hint orelse "" });
    for (parts) |part| {
        if (std.mem.indexOf(u8, text, part) == null) {
            std.debug.print("missing \"{s}\" in: {s}\n", .{ part, text });
            return error.TestExpectedPart;
        }
    }
}

test "load: errors" {
    const ec_pem = "testdata/tls/server-ec.pem";
    const ec_key = "testdata/tls/server-ec.key";
    try expectLoadError("testdata/tls/none.pem", ec_key, &.{"testdata/tls/none.pem"});
    try expectLoadError(ec_pem, "testdata/tls/none.key", &.{"testdata/tls/none.key"});
    try expectLoadError(ec_key, ec_key, &.{ ec_key, "certificate" });
    try expectLoadError(ec_pem, ec_pem, &.{ ec_pem, "key" });
    try expectLoadError(ec_pem, "testdata/tls/encrypted.key", &.{ "testdata/tls/encrypted.key", "key" });
    try expectLoadError("testdata/tls/p521.pem", "testdata/tls/p521.key", &.{ "testdata/tls/p521.key", "key" });
    try expectLoadError("testdata/tls/long-chain.pem", ec_key, &.{ "testdata/tls/long-chain.pem", "certificate" });
    try expectLoadError("testdata/tls/server-rsa.pem", "testdata/tls/server-rsa-pkcs1.key", &.{ "testdata/tls/server-rsa-pkcs1.key", "key", "openssl pkcs8 -topk8 -nocrypt" });
    try expectLoadError(ec_pem, "testdata/tls/server-rsa.key", &.{"does not match"});
    try expectLoadError(ec_pem, "testdata/tls/other-ec.key", &.{"does not match"});
}

test "warning: an expired certificate" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var d: types.Diagnostic = .{ .arena = arena.allocator() };
    var pair = try load(gpa, std.testing.io, "testdata/tls/expired.pem", "testdata/tls/expired.key", &d);
    defer pair.deinit(gpa);
    var buf: [128]u8 = undefined;
    const text = pair.warning(1_800_000_000, &buf).?;
    try std.testing.expect(std.mem.startsWith(u8, text, "warning:"));
    try std.testing.expect(std.mem.indexOf(u8, text, "certificate") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "2001-01-01") != null);
    try std.testing.expectEqual(@as(?[]const u8, null), pair.warning(960_000_000, &buf));
}

// Fuzz tests (design D9): the server handshake over untrusted bytes.

/// A ClientHello as the library's client sends it (TLS 1.3 and 1.2
/// suites, ALPN `h2`), captured by running the client against no server.
fn clientHello(gpa: std.mem.Allocator) ![]u8 {
    // The library wants room for a record in both buffers.
    var out = try Io.Writer.Allocating.initCapacity(gpa, lib.output_buffer_len);
    errdefer out.deinit();
    var in_buf: [lib.input_buffer_len]u8 = undefined;
    var in: Io.Reader = .fixed(&in_buf);
    in.end = 0;
    var rng = try Random.init(std.testing.io);
    _ = lib.client(&in, &out.writer, .{
        .rng = rng.random(),
        .now = Io.Clock.real.now(std.testing.io),
        .host = "localhost",
        .root_ca = .empty,
        .alpn_protocols = alpn,
    }) catch {};
    return out.toOwnedSlice();
}

/// Runs the server's handshake over `input` (then reads what a client
/// would send next), writing into nothing; any error is fine, a panic or
/// a leak is not.
fn fuzzHandshake(pair: *Pair, smith: *std.testing.Smith) anyerror!void {
    // The input in a buffer as large as the server's socket reader's.
    var buf: [32 * 1024]u8 = undefined;
    const len = smith.slice(buf[0..4096]);
    var in: Io.Reader = .fixed(&buf);
    in.end = len;
    var sink_buf: [lib.output_buffer_len]u8 = undefined;
    var sink: Io.Writer.Discarding = .init(&sink_buf);
    var conn = accept(std.testing.io, &in, &sink.writer, pair) catch return;
    var clear_buf: [lib.input_buffer_len]u8 = undefined;
    var clear = conn.reader(&clear_buf);
    _ = clear.interface.discardRemaining() catch {};
}

test "fuzz: the server handshake and the records after it never panic or leak" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var d: types.Diagnostic = .{ .arena = arena.allocator() };
    var pair = try load(gpa, std.testing.io, "testdata/tls/server-ec.pem", "testdata/tls/server-ec.key", &d);
    defer pair.deinit(gpa);
    const hello = try clientHello(gpa);
    defer gpa.free(hello);
    try std.testing.expect(hello.len > 5 and hello[0] == 22);
    // The hello, the hello followed by records (a change cipher spec, an
    // application data record), cut off, and plaintext HTTP/2.
    const after = try std.mem.concat(gpa, u8, &.{ hello, "\x14\x03\x03\x00\x01\x01", "\x17\x03\x03\x00\x05hello" });
    defer gpa.free(after);
    try std.testing.fuzz(&pair, fuzzHandshake, .{ .corpus = &.{
        hello,
        after,
        hello[0 .. hello.len / 2],
        "\x16\x03\x01\x00\x04\x01\x00\x00\x00",
        "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n",
    } });
}
