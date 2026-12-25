//! `ycode --install` / `ycode --update [version]` — self-install & self-update.
//!
//! --install (offline, the manual-download path):
//!   Someone downloads a ycode binary by hand (browser, scp, AirDrop), drops it
//!   anywhere, chmod +x, then runs it ONCE with --install: the binary copies
//!   ITSELF to the user's bin directory (read own exe → write sibling →
//!   rename). No network, no scripts. Re-running after a version bump there
//!   updates in place; same version → "already installed".
//!
//! --update [version] (online):
//!   Fetch the latest release (or the pinned version) and install it. Mirrors
//!   install.sh: SHA256 checked against the SAME source's SHA256SUMS, atomic
//!   replace, macOS un-quarantine + ad-hoc re-sign. Sources in order:
//!   https://ycode.yumakeji.cn/dl/<version>/ (fast in CN), GitHub Releases
//!   (global fallback). Network failure → clear error, exit 1.
//!
//! Destination for both: `~/.local/bin/ycode` (POSIX) / `%LOCALAPPDATA%\ycode
//! \ycode.exe` (Windows), overridable with `YCODE_INSTALL_DIR`.
//!
//! Runs before any config load; needs no config, model, or session.

const std = @import("std");
const builtin = @import("builtin");
const platform = @import("../platform.zig");

const primary_base = "https://ycode.yumakeji.cn/dl/";
const github_base = "https://github.com/pengkebao/ycode/releases/download/v";

const sha_hex_len = 64;
/// Release binaries are ~4 MB; the cap only bounds a hostile response.
const max_binary_bytes: usize = 64 << 20;
const max_sums_bytes: usize = 4 << 10;

/// 0.17.1's std.http.Client has no timeout support (ConnectTcpOptions.timeout
/// is a TODO in std — never wired to the socket), so a hung/unreachable
/// server would stall `--update` forever. This watchdog mirrors install.sh's
/// `curl --connect-timeout 10 --retry 2` roughly: a whole-run budget, then
/// die loudly. 90s is generous for the primary site and enough for one slow
/// GitHub attempt.
const update_deadline_ns: u64 = 90 * std.time.ns_per_s;

/// std.Io.Threaded's private kernel-bug retry cap (SHARING_VIOLATION is
/// spuriously returned for a while even after an exe image is released).
const max_windows_kernel_bug_retries: u5 = 13;

fn startWatchdog(io: std.Io) void {
    const t = std.Thread.spawn(.{}, watchdog, .{io}) catch return; // best effort
    t.detach();
}

fn watchdog(io: std.Io) void {
    io.sleep(.fromNanoseconds(update_deadline_ns), .awake) catch {};
    std.debug.print(
        "ycode update: timed out after {d}s — aborting (network too slow or unreachable)\n",
        .{update_deadline_ns / std.time.ns_per_s},
    );
    std.process.exit(1);
}

/// `ycode --install` — install THIS binary to the user's bin directory.
/// Zero network: the bytes come from the running executable itself. This is
/// the manual-download path: browser / scp / AirDrop a ycode binary anywhere,
/// chmod +x, run it once with --install, done.
pub fn runInstall(
    alloc: std.mem.Allocator,
    io: std.Io,
    environ: std.process.Environ,
    self_version: []const u8,
) u8 {
    var target = InstallTarget.detect(alloc, environ) orelse {
        say("cannot determine the install location (set HOME / LOCALAPPDATA, or YCODE_INSTALL_DIR)");
        return 1;
    };
    defer target.deinit(alloc);
    sayf("installing this binary (v{s}) → {s}", .{ self_version, target.dest_path });

    const self_path = std.process.executablePathAlloc(io, alloc) catch null;
    defer if (self_path) |p| alloc.free(p);
    if (self_path == null or self_path.?.len == 0) {
        say("cannot locate the running executable — use '--update' to fetch a release instead");
        return 1;
    }

    // Running FROM the destination already (e.g. ~/.local/bin/ycode --install)?
    // Compare REAL paths: executablePathAlloc resolves symlinks (/tmp →
    // /private/tmp on macOS), so a string compare would never match.
    {
        var dest_real_buf: [std.fs.max_path_bytes]u8 = undefined;
        const dest_dir_path = dirName(target.dest_path);
        const dest_base = target.dest_path[dest_dir_path.len..];
        const stripped_base = if (dest_base.len > 0) dest_base[1..] else "ycode";
        var dr = std.Io.Dir.openDirAbsolute(io, dest_dir_path, .{}) catch null;
        if (dr) |*d| {
            defer d.close(io);
            if (d.realPathFile(io, stripped_base, &dest_real_buf)) |n| {
                if (std.mem.eql(u8, dest_real_buf[0..n], self_path.?)) {
                    sayf("v{s} is already installed at {s} — nothing to do", .{ self_version, target.dest_path });
                    say("run 'ycode' to start");
                    return 0;
                }
            } else |_| {}
        }
    }

    const binary = readSelfBytes(io, alloc, self_path.?) orelse {
        say("cannot read the running executable — use '--update' to fetch a release instead");
        return 1;
    };
    defer alloc.free(binary);

    // Idempotence: a same-version ycode already lives at the destination?
    if (installedVersionAt(io, alloc, target.dest_path)) |existing| {
        defer alloc.free(existing);
        if (std.mem.eql(u8, existing, self_version)) {
            sayf("v{s} is already installed at {s} — nothing to do", .{ self_version, target.dest_path });
            say("run 'ycode' to start");
            return 0;
        }
        sayf("updating {s} → {s}", .{ existing, self_version });
    }

    return finishInstall(io, alloc, environ, binary, self_version, target);
}

/// `ycode --update [version]` — fetch a release over the network (latest by
/// default, or the pinned version) and install it. Never falls back to the
/// running binary: if the network fails, say so and exit 1.
pub fn runUpdate(
    alloc: std.mem.Allocator,
    io: std.Io,
    environ: std.process.Environ,
    self_version: []const u8,
    version_arg: ?[]const u8,
) u8 {
    startWatchdog(io);

    var version_buf: [64]u8 = undefined;
    const version: []const u8 = if (version_arg) |arg|
        parseVersionArg(arg, &version_buf) catch {
            say("version must look like 0.2.0 (digits, dots, dashes)");
            return 1;
        }
    else blk: {
        say("checking the latest release…");
        break :blk fetchLatestVersion(io, &version_buf) catch {
            say("cannot reach ycode.yumakeji.cn or GitHub to look up the latest release — check your network");
            return 1;
        };
    };
    sayf("updating to v{s} (this binary is v{s})", .{ version, self_version });

    var target = InstallTarget.detect(alloc, environ) orelse {
        say("cannot determine the install location (set HOME / LOCALAPPDATA, or YCODE_INSTALL_DIR)");
        return 1;
    };
    defer target.deinit(alloc);
    sayf("destination {s}", .{target.dest_path});

    // Idempotence: the destination already has this exact version?
    if (installedVersionAt(io, alloc, target.dest_path)) |existing| {
        defer alloc.free(existing);
        if (std.mem.eql(u8, existing, version)) {
            sayf("{s} is already installed at {s} — nothing to do", .{ version, target.dest_path });
            say("run 'ycode' to start");
            return 0;
        }
        sayf("updating {s} → {s}", .{ existing, version });
    }

    const binary = tryDownload(alloc, io, version) orelse return 1;
    defer alloc.free(binary);

    return finishInstall(io, alloc, environ, binary, version, target);
}

/// Shared tail of both entry points: atomic replace + platform finishing +
/// the success report. `binary` is freed by the caller.
fn finishInstall(
    io: std.Io,
    alloc: std.mem.Allocator,
    environ: std.process.Environ,
    binary: []const u8,
    version: []const u8,
    target: InstallTarget,
) u8 {
    const t = target;
    installBinary(io, alloc, binary, t.dest_path) catch |e| {
        switch (e) {
            error.DestBusy => sayf(
                "cannot replace {s} — close running ycode sessions and retry",
                .{t.dest_path},
            ),
            error.DestPermission => sayf(
                "cannot create {s} — check permissions",
                .{dirName(t.dest_path)},
            ),
            else => sayf("cannot write {s} — check permissions", .{t.dest_path}),
        }
        return 1;
    };

    sayf("{s} installed → {s}", .{ version, t.dest_path });
    printPathHint(alloc, environ, t.install_dir);
    // Make `ycode` resolvable in THIS session too (the registry write above
    // only reaches NEW processes). Best-effort: a failed patch must not fail
    // an install that already succeeded.
    if (platform.is_windows) {
        if (platform.envGetAlloc(alloc, environ, "PATH")) |p| {
            defer alloc.free(p);
            // Only patch if install_dir is not already an entry.
            if (!platform.pathListContains(p, ';', t.install_dir, true)) {
                const np = alloc.print("{s};{s}", .{ t.install_dir, p }) catch null;
                if (np) |v| {
                    defer alloc.free(v);
                    platform.setProcessEnvVar("PATH", v);
                }
            }
        }
    }
    say("run 'ycode' to start. First time: /login to add a provider (API key), then just talk.");
    return 0;
}

/// Bytes of the running executable, for offline self-install. null when the
/// file is gone (Linux “(deleted)”) or suspiciously small.
fn readSelfBytes(io: std.Io, alloc: std.mem.Allocator, path: []const u8) ?[]u8 {
    const data = std.Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(max_binary_bytes + 1)) catch return null;
    if (data.len < 1024) {
        alloc.free(data);
        return null;
    }
    return data;
}

/// Download `version` from the first source that serves a checksum-matching
/// binary. All failure modes print their own message.
fn tryDownload(alloc: std.mem.Allocator, io: std.Io, version: []const u8) ?[]u8 {
    var client = std.http.Client{ .allocator = alloc, .io = io };
    defer std.http.Client.deinit(&client);

    const asset_name = assetName(alloc) catch {
        say("this platform has no release asset (x64 / arm64 only)");
        return null;
    };
    defer alloc.free(asset_name);

    const sources = [_]struct { label: []const u8, base: []const u8 }{
        .{ .label = "ycode.yumakeji.cn", .base = primary_base },
        .{ .label = "github.com", .base = github_base },
    };
    for (sources) |src| {
        sayf("downloading v{s} from {s}…", .{ version, src.label });
        const got = trySource(alloc, &client, src.base, version, asset_name) catch |e| switch (e) {
            error.NotFound => {
                say("   not on this source, trying the next…");
                continue;
            },
            error.ChecksumMismatch => {
                say("   checksum mismatch — trying the next source…");
                continue;
            },
            error.BadChecksums => {
                say("   malformed SHA256SUMS — trying the next source…");
                continue;
            },
            else => {
                say("   download failed — trying the next source…");
                continue;
            },
        };
        return got;
    }
    say("download failed from ycode.yumakeji.cn and GitHub — nothing was installed");
    return null;
}

/// Fetch SHA256SUMS, parse it, fetch the binary, verify. Returns the verified
/// binary bytes (caller frees) — nothing is written to disk before the hash
/// matches, so a bad source can never leave a half-installed state.
fn trySource(
    alloc: std.mem.Allocator,
    client: *std.http.Client,
    base: []const u8,
    version: []const u8,
    asset_name: []const u8,
) ![]u8 {
    const sums_url = try std.fmt.allocPrint(alloc, "{s}{s}/SHA256SUMS", .{ base, version });
    defer alloc.free(sums_url);
    const sums = try fetchLimited(alloc, client, sums_url, max_sums_bytes, true);
    defer alloc.free(sums);
    const expected_hex = expectedShaFor(sums, asset_name) orelse return error.BadChecksums;

    const bin_url = try std.fmt.allocPrint(alloc, "{s}{s}/{s}", .{ base, version, asset_name });
    defer alloc.free(bin_url);
    const binary = try fetchLimited(alloc, client, bin_url, max_binary_bytes, false);
    errdefer alloc.free(binary);

    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(binary, &digest, .{});
    var hex_buf: [sha_hex_len]u8 = undefined;
    _ = std.fmt.bufPrint(&hex_buf, "{x}", .{&digest}) catch unreachable;
    if (!std.mem.eql(u8, &hex_buf, expected_hex)) return error.ChecksumMismatch;
    say("   sha256 ok");
    return binary;
}

/// GET with a size cap. 404/410 → error.NotFound; anything else non-200 is an
/// error (a stale mirror returning 200 with junk is caught by the hash).
fn fetchLimited(
    alloc: std.mem.Allocator,
    client: *std.http.Client,
    url: []const u8,
    max_bytes: usize,
    not_found_ok: bool,
) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(alloc);
    errdefer aw.deinit();
    const res = client.fetch(.{ .location = .{ .url = url }, .response_writer = &aw.writer }) catch |e| {
        aw.deinit();
        return e;
    };
    const body = aw.toOwnedSlice() catch {
        aw.deinit();
        return error.OutOfMemory;
    };
    if (body.len > max_bytes) {
        alloc.free(body);
        return error.StreamTooLong;
    }
    if (res.status == .not_found or res.status == .gone) {
        alloc.free(body);
        if (not_found_ok) return error.NotFound;
        return error.NotFound;
    }
    if (res.status != .ok) {
        alloc.free(body);
        return error.UnexpectedStatus;
    }
    return body;
}

/// `<64 hex><spaces><filename>` lines → expected hex for `asset_name`.
/// Skips blank/malformed lines; requires the filename to match exactly
/// (bounded by separator spaces), so "ycode-linux-x64" never matches "…-x64-musl".
fn expectedShaFor(sums: []const u8, asset_name: []const u8) ?[]const u8 {
    var it = std.mem.tokenizeScalar(u8, sums, '\n');
    while (it.next()) |line_raw| {
        const line = std.mem.trim(u8, line_raw, " \r\t");
        if (line.len < sha_hex_len + 2) continue;
        for (line[0..sha_hex_len]) |c| switch (c) {
            '0'...'9', 'a'...'f' => {},
            else => continue, // SUMS is published lowercase; A-F is foreign
        };
        if (line[sha_hex_len] != ' ') continue;
        const name = std.mem.trim(u8, line[sha_hex_len..], " \t");
        if (std.mem.eql(u8, name, asset_name)) return line[0..sha_hex_len];
    }
    return null;
}

/// Write beside the destination, rename over it (atomic; a running ycode keeps
/// its old inode on POSIX). macOS finishing: un-quarantine + ad-hoc sign.
fn installBinary(
    io: std.Io,
    alloc: std.mem.Allocator,
    binary: []const u8,
    dest_path: []const u8,
) !void {
    const dir_path = dirName(dest_path);
    const base_name = dest_path[dir_path.len..];
    const sibling = if (base_name.len > 0) base_name[1..] else "ycode"; // strip separator
    const tmp_name = std.fmt.allocPrint(
        alloc,
        "{s}{s}",
        .{ sibling, if (platform.is_windows) ".new" else ".install.tmp" },
    ) catch return error.InstallFailed;
    defer alloc.free(tmp_name);

    // Open the DESTINATION directory: writeFile/rename sub_paths are relative
    // to a Dir handle, not to the text of dir_path — using .cwd() would drop
    // the sibling next to the current directory instead of beside the target.
    var dest_dir: ?std.Io.Dir = std.Io.Dir.openDirAbsolute(io, dir_path, .{}) catch null;
    if (dest_dir == null) {
        // Fresh machine: create the directory chain (e.g. ~/.local/bin), then retry.
        std.Io.Dir.cwd().createDirPath(io, dir_path) catch return error.DestPermission;
        dest_dir = std.Io.Dir.openDirAbsolute(io, dir_path, .{}) catch return error.DestPermission;
    }
    defer if (dest_dir) |*d| d.close(io);

    // Windows self-replacement: a running exe is locked by the OS — rename
    // OVER it fails with a sharing violation (FileBusy). When the running
    // binary IS the destination (`ycode --update` from inside an installed
    // ycode, the common case), rename the OLD file aside first: Windows
    // allows renaming an open exe (the lock is on WRITE access to the image,
    // not on the dir entry); the old image keeps running from the .old inode
    // until exit.
    var old_moved: ?[]const u8 = null;
    if (platform.is_windows and isSelfUpdate(alloc, dest_path)) {
        if (std.fmt.allocPrint(alloc, "{s}.old", .{sibling})) |oname| {
            dest_dir.?.deleteFile(io, oname) catch {}; // stale .old from a past run
            if (renameAsideLiveImage(io, dest_dir.?, sibling, oname)) {
                old_moved = oname;
            } else |e| {
                alloc.free(oname);
                // Not locked after all? Fall through — normal rename-over.
                if (e != error.FileNotFound) return error.DestBusy;
            }
        } else |_| {}
    }
    defer if (old_moved) |om| alloc.free(om);

    // Write the sibling inside the destination dir, then flip it into place.
    dest_dir.?.writeFile(io, .{
        .sub_path = tmp_name,
        .data = binary,
        .flags = .{ .permissions = if (platform.is_windows) .default_file else .fromMode(0o755) },
    }) catch |e| {
        if (old_moved) |om| dest_dir.?.rename(om, dest_dir.?, sibling, io) catch {}; // restore
        return switch (e) {
            error.AccessDenied, error.PermissionDenied, error.ReadOnlyFileSystem => error.DestPermission,
            else => error.InstallFailed,
        };
    };
    dest_dir.?.rename(tmp_name, dest_dir.?, sibling, io) catch |e| {
        dest_dir.?.deleteFile(io, tmp_name) catch {};
        if (old_moved) |om| dest_dir.?.rename(om, dest_dir.?, sibling, io) catch {}; // restore
        return switch (e) {
            error.AccessDenied, error.FileBusy => error.DestBusy,
            else => error.InstallFailed,
        };
    };

    // The old image is dead weight once the new exe is in place. Best-effort
    // delete: on Windows the running process still holds the .old file open,
    // so this usually fails and leaves ycode.exe.old behind — harmless, and
    // the next self-update deletes it before renaming (see above).
    if (old_moved) |om| dest_dir.?.deleteFile(io, om) catch {};

    // macOS finishing: drop quarantine (Gatekeeper) and ad-hoc re-sign —
    // arm64 Macs refuse unsigned executables outright. install.sh does the
    // same; both steps are best-effort (a missing xattr must not fail us).
    if (builtin.os.tag == .macos) {
        const xattr_argv = [_][]const u8{ "/usr/bin/xattr", "-d", "com.apple.quarantine", dest_path };
        if (std.process.run(alloc, io, .{ .argv = &xattr_argv })) |res| {
            alloc.free(res.stdout);
            alloc.free(res.stderr);
        } else |_| {}
        const sign_argv = [_][]const u8{ "/usr/bin/codesign", "-f", "-s", "-", dest_path };
        if (std.process.run(alloc, io, .{ .argv = &sign_argv })) |res| {
            alloc.free(res.stdout);
            alloc.free(res.stderr);
        } else |_| {}
    }
}

/// Move `sibling` (the running ycode image) to `new_name` within the same
/// directory. `Dir.rename` cannot do this: its Windows implementation opens
/// the SOURCE with GENERIC_WRITE|DELETE, and the kernel refuses WRITE access
/// to a file currently mapped as an executable image (SHARING_VIOLATION ->
/// we'd report DestBusy on every self-update). But the image lock does NOT
/// cover delete/rename access: opening the live exe with DELETE-only access
/// via NtCreateFile succeeds, and NtSetInformationFile(FileRenameInformation,
/// ReplaceIfExists) then renames it while the running process keeps
/// executing from the renamed (still-open) image. Verified live: two ycode
/// sessions running from the install dir, rename aside + rename back both
/// STATUS_SUCCESS, sessions unaffected.
fn renameAsideLiveImage(
    io: std.Io,
    dir: std.Io.Dir,
    sibling: []const u8,
    new_name: []const u8,
) !void {
    if (builtin.os.tag != .windows) return error.Unsupported;
    const w = std.os.windows;

    // NT paths relative to a RootDirectory handle must NOT carry the DOS
    // device prefix (\\?\) — that prefix is only meaningful for win32 path
    // based APIs, and the kernel rejects it inside an ObjectName that already
    // has a RootDirectory (OBJECT_NAME_INVALID).
    const old_w = try std.unicode.utf8ToUtf16LeAllocZ(std.heap.page_allocator, sibling);
    defer std.heap.page_allocator.free(old_w);
    const new_w = try std.unicode.utf8ToUtf16LeAllocZ(std.heap.page_allocator, new_name);
    defer std.heap.page_allocator.free(new_w);

    // DELETE-only open of the live image. SYNCHRONIZE + SYNCHRONOUS_NONALERT
    // so the call behaves like every other synchronous Io operation; share
    // mode VALID_FLAGS (R|W|D) so the open succeeds while every ycode process
    // holds the image mapped.
    var file_handle: w.HANDLE = undefined;
    {
        var iosb: w.IO_STATUS_BLOCK = undefined;
        var object_name = w.UNICODE_STRING.init(old_w);
        const obj_attr = w.OBJECT.ATTRIBUTES{
            .RootDirectory = dir.handle,
            .ObjectName = &object_name,
        };
        var attempt: u5 = 0;
        while (true) {
            const rc = w.ntdll.NtCreateFile(
                &file_handle,
                .{ .STANDARD = .{ .RIGHTS = .{ .DELETE = true }, .SYNCHRONIZE = true } },
                &obj_attr,
                &iosb,
                null,
                .{ .NORMAL = true },
                .VALID_FLAGS,
                .OPEN,
                .{ .IO = .SYNCHRONOUS_NONALERT, .NON_DIRECTORY_FILE = true },
                null,
                0,
            );
            switch (rc) {
                .SUCCESS => break,
                // dirRenameWindowsInner works around a kernel bug where
                // SHARING_VIOLATION is returned for a while even AFTER an exe
                // image is released; retry the same way.
                .SHARING_VIOLATION => {
                    if (max_windows_kernel_bug_retries - attempt == 0) return error.FileBusy;
                    const backoff_ms: i64 = @as(i64, 1) << @intCast(attempt);
                    io.sleep(.fromMilliseconds(backoff_ms), .awake) catch {};
                    attempt += 1;
                },
                .ACCESS_DENIED => return error.AccessDenied,
                .OBJECT_NAME_NOT_FOUND, .OBJECT_PATH_NOT_FOUND => return error.FileNotFound,
                else => return w.unexpectedStatus(rc),
            }
        }
    }
    defer w.CloseHandle(file_handle);

    // Rename by handle: FileRenameInformation (class 10, the legacy form —
    // proved sufficient on Win10/11) with ReplaceIfExists=TRUE. Flags must be
    // 0 on the legacy class; POSIX_SEMANTICS etc. are FileRenameInformationEx
    // flags. Relative to the same RootDirectory handle.
    const rename_info = try std.heap.page_allocator.alignedAlloc(
        u8,
        std.mem.Alignment.fromByteUnits(@alignOf(w.FILE.RENAME_INFORMATION)),
        @sizeOf(w.FILE.RENAME_INFORMATION),
    );
    defer std.heap.page_allocator.free(rename_info);
    const ri: *w.FILE.RENAME_INFORMATION = @ptrCast(@alignCast(rename_info.ptr));
    ri.* = .init(.{
        .RootDirectory = dir.handle,
        .FileName = new_w[0 .. new_w.len - 1], // exclude the NUL terminator
    });

    var iosb: w.IO_STATUS_BLOCK = undefined;
    var attempt: u5 = 0;
    while (true) {
        const rc = w.ntdll.NtSetInformationFile(
            file_handle,
            &iosb,
            rename_info.ptr,
            @intCast(@sizeOf(w.FILE.RENAME_INFORMATION)),
            .Rename,
        );
        switch (rc) {
            .SUCCESS => return,
            .ACCESS_DENIED => {
                // Same kernel-bug retry policy as the std rename path.
                if (max_windows_kernel_bug_retries - attempt == 0) return error.AccessDenied;
                const backoff_ms: i64 = @as(i64, 1) << @intCast(attempt);
                io.sleep(.fromMilliseconds(backoff_ms), .awake) catch {};
                attempt += 1;
            },
            .OBJECT_NAME_COLLISION => return error.PathAlreadyExists,
            .OBJECT_NAME_NOT_FOUND, .OBJECT_PATH_NOT_FOUND => return error.FileNotFound,
            else => return w.unexpectedStatus(rc),
        }
    }
}

/// Does the RUNNING executable live at `dest_path`? Compare by full path
/// (case-insensitive on Windows, matching the filesystem). True for the
/// common `ycode --update` from inside an installed ycode, false for e.g.
/// `ycode.exe` copied to a temp dir and run from there.
fn isSelfUpdate(alloc: std.mem.Allocator, dest_path: []const u8) bool {
    const self_path = std.process.executablePathAlloc(std.Io.Threaded.global_single_threaded.io(), alloc) catch return false;
    defer alloc.free(self_path);
    if (platform.is_windows) return std.ascii.eqlIgnoreCase(self_path, dest_path);
    return std.mem.eql(u8, self_path, dest_path);
}

/// "latest" → GET <primary>latest/version.txt ("0.2.0 1430818 …") and take
/// the first token; an explicit "0.2.0"/"v0.2.0" is validated and used as-is.
/// "0.2.0" / "v0.2.0" → validated version string in `buf`.
fn parseVersionArg(arg: []const u8, buf: *[64]u8) ![]const u8 {
    const v = if (arg.len > 1 and (arg[0] == 'v' or arg[0] == 'V')) arg[1..] else arg;
    if (!looksLikeVersion(v)) return error.BadVersion;
    @memcpy(buf[0..v.len], v);
    return buf[0..v.len];
}

/// GET <primary>latest/version.txt ("0.2.0 1430818 …") → first token.
fn fetchLatestVersion(io: std.Io, buf: *[64]u8) ![]const u8 {
    const url = primary_base ++ "latest/version.txt";
    var client = std.http.Client{ .allocator = std.heap.page_allocator, .io = io };
    defer std.http.Client.deinit(&client);
    const body = fetchLimited(std.heap.page_allocator, &client, url, 256, true) catch return error.NoNetwork;
    defer std.heap.page_allocator.free(body);
    const line = firstToken(body) orelse return error.BadVersion;
    if (!looksLikeVersion(line)) return error.BadVersion;
    @memcpy(buf[0..line.len], line);
    return buf[0..line.len];
}

fn looksLikeVersion(v: []const u8) bool {
    if (v.len == 0 or v.len > 32) return false;
    if (!std.ascii.isDigit(v[0])) return false; // "v" prefix already stripped
    if (v[v.len - 1] == '.') return false; // "0.2." is a typo, not a release
    var saw_digit = false;
    for (v) |c| switch (c) {
        '0'...'9' => saw_digit = true,
        '.', '-', '+', 'a'...'z', 'A'...'Z' => {},
        else => return false, // no shell metacharacters, spaces, etc.
    };
    return saw_digit;
}

/// Version at `path`, if any: run `<path> --version`, parse
/// "ycode v0.2.0 (1430818)". printVersion writes to stderr (std.debug.print),
/// so scan stdout first, then stderr. Missing file, non-executable, or
/// unrecognized output → null ("not installed here"; the install proceeds).
fn installedVersionAt(io: std.Io, alloc: std.mem.Allocator, path: []const u8) ?[]u8 {
    const argv = [_][]const u8{ path, "--version" };
    const res = std.process.run(alloc, io, .{ .argv = &argv, .stderr_limit = .limited(256), .stdout_limit = .limited(4 << 10) }) catch return null;
    defer alloc.free(res.stdout);
    defer alloc.free(res.stderr);
    const printed = if (firstTokenLine(res.stdout) != null) res.stdout else res.stderr;
    const line = firstTokenLine(printed) orelse return null;
    var it = std.mem.tokenizeAny(u8, line, " \t");
    _ = it.next() orelse return null; // "ycode"
    const v = it.next() orelse return null; // "v0.2.0" / "v0.2.1-dev"
    if (v.len < 2 or v[0] != 'v') return null;
    // Same charset as looksLikeVersion (semver-ish); output is NOT used as a
    // command, only compared against build_info.version, so letters in
    // prerelease suffixes ("0.2.1-dev") must pass.
    for (v[1..]) |c| switch (c) {
        '0'...'9', '.', '-', '+', 'a'...'z', 'A'...'Z' => {},
        else => return null,
    };
    return alloc.dupe(u8, v[1..]) catch null;
}

fn printPathHint(alloc: std.mem.Allocator, environ: std.process.Environ, install_dir: []const u8) void {
    if (platform.is_windows) {
        // The offline --install path has no install.ps1 behind it: set the
        // user PATH ourselves (HKCU\Environment, no admin needed). The
        // in-process env is already patched by the caller for THIS session.
        if (platform.userPathAdd(install_dir)) {
            sayf("{s} added to your user PATH (new terminals will find 'ycode')", .{install_dir});
        } else {
            say("");
            say("could not update the user PATH automatically — add this directory to PATH by hand:");
            say("");
            sayf("    {s}", .{install_dir});
            say("");
        }
        return;
    }
    const path_env = platform.envGetAlloc(alloc, environ, "PATH") orelse return;
    defer alloc.free(path_env);
    if (platform.pathListContains(path_env, ':', install_dir, false)) return; // already on PATH
    say("");
    say("ycode is not on your PATH. Add this line to ~/.zshrc (or ~/.bashrc):");
    say("");
    sayf("    export PATH=\"$PATH:{s}\"", .{install_dir});
    say("");
}

// ---- helpers ------------------------------------------------------------------

fn say(msg: []const u8) void {
    std.debug.print("ycode install: {s}\n", .{msg});
}

fn sayf(comptime fmt: []const u8, args: anytype) void {
    std.debug.print("ycode install: " ++ fmt ++ "\n", args);
}

fn firstToken(body: []const u8) ?[]const u8 {
    var it = std.mem.tokenizeAny(u8, body, " \t\r\n");
    return it.next();
}

fn firstTokenLine(bytes: []const u8) ?[]const u8 {
    const nl = std.mem.indexOfScalar(u8, bytes, '\n') orelse bytes.len;
    const line = std.mem.trim(u8, bytes[0..nl], " \t\r");
    return if (line.len == 0) null else line;
}

/// Release asset for the RUNNING binary's platform, e.g. "ycode-macos-arm64",
/// "ycode-linux-x64-musl", "ycode-windows-x64.exe". Compiled in, so `--install`
/// always picks the flavor matching the binary the user is running.
fn assetName(alloc: std.mem.Allocator) ![]u8 {
    const arch: []const u8 = switch (builtin.cpu.arch) {
        .aarch64 => "arm64",
        .x86_64 => "x64",
        else => return error.UnsupportedPlatform,
    };
    const tag: []const u8 = switch (builtin.os.tag) {
        .macos => "macos",
        .linux => "linux",
        .windows => "windows",
        else => return error.UnsupportedPlatform,
    };
    const suffix: []const u8 = switch (builtin.os.tag) {
        .linux => if (builtin.abi == .musl) "-musl" else "",
        .windows => ".exe",
        else => "",
    };
    return std.fmt.allocPrint(alloc, "ycode-{s}-{s}{s}", .{ tag, arch, suffix });
}

fn dirName(path: []const u8) []const u8 {
    const idx = std.mem.lastIndexOfAny(u8, path, if (platform.is_windows) "/\\" else "/") orelse
        return if (platform.is_windows) "C:\\" else "/";
    if (idx == 0) return "/";
    return path[0..idx];
}

const InstallTarget = struct {
    install_dir: []u8,
    dest_path: []u8,

    /// `YCODE_INSTALL_DIR` > Windows `%LOCALAPPDATA%\ycode` > POSIX `~/.local/bin`.
    /// Mirrors install.sh / install.ps1 defaults exactly.
    fn detect(alloc: std.mem.Allocator, environ: std.process.Environ) ?InstallTarget {
        if (platform.envGetAlloc(alloc, environ, "YCODE_INSTALL_DIR")) |dir| {
            const trimmed = trimTrailingSlashes(dir);
            const name: []const u8 = if (platform.is_windows) "ycode.exe" else "ycode";
            const sep: []const u8 = if (platform.is_windows) "\\" else "/";
            const joined = std.fmt.allocPrint(alloc, "{s}{s}{s}", .{ trimmed, sep, name }) catch {
                alloc.free(dir);
                return null;
            };
            // install_dir keeps the (possibly untrimmed) caller-provided copy.
            return .{ .install_dir = dir, .dest_path = joined };
        }
        if (platform.is_windows) {
            const local = platform.envGetAlloc(alloc, environ, "LOCALAPPDATA") orelse return null;
            defer alloc.free(local);
            const trimmed = trimTrailingSlashes(local);
            const dir = std.fmt.allocPrint(alloc, "{s}\\ycode", .{trimmed}) catch return null;
            const joined = std.fmt.allocPrint(alloc, "{s}\\ycode\\ycode.exe", .{trimmed}) catch {
                alloc.free(dir);
                return null;
            };
            return .{ .install_dir = dir, .dest_path = joined };
        }
        const home = platform.envGetAlloc(alloc, environ, "HOME") orelse return null;
        defer alloc.free(home);
        const trimmed = trimTrailingSlashes(home);
        const dir = std.fmt.allocPrint(alloc, "{s}/.local/bin", .{trimmed}) catch return null;
        const joined = std.fmt.allocPrint(alloc, "{s}/.local/bin/ycode", .{trimmed}) catch {
            alloc.free(dir);
            return null;
        };
        return .{ .install_dir = dir, .dest_path = joined };
    }

    fn deinit(self: *InstallTarget, alloc: std.mem.Allocator) void {
        alloc.free(self.install_dir);
        alloc.free(self.dest_path);
    }
};

fn trimTrailingSlashes(p: []const u8) []const u8 {
    var end = p.len;
    while (end > 1 and (p[end - 1] == '/' or (platform.is_windows and p[end - 1] == '\\'))) end -= 1;
    return p[0..end];
}

test "expectedShaFor matches the exact asset, ignores foreign lines" {
    const sums =
        "0a3e8c1362101cfb04eb5bb3d66e12804adddd18e9e50eaac4849b1403dca1e9  ycode-linux-arm64\n" ++
        "a52c66b8c666f76a415c01ef98c5de73e2c7b0abc1bc40e0496b9feaad82d499  ycode-macos-arm64\n" ++
        "86f907c6d9491b8252e9e03759744daadee699f4dc305b20d383c0923af4bc89  ycode-windows-x64.exe\n";
    const got = expectedShaFor(sums, "ycode-macos-arm64").?;
    try std.testing.expectEqualStrings("a52c66b8c666f76a415c01ef98c5de73e2c7b0abc1bc40e0496b9feaad82d499", got);
    try std.testing.expectEqualStrings(
        "0a3e8c1362101cfb04eb5bb3d66e12804adddd18e9e50eaac4849b1403dca1e9",
        expectedShaFor(sums, "ycode-linux-arm64").?,
    );
    // Exact-name matching: the musl sibling must not satisfy the plain name.
    try std.testing.expect(expectedShaFor(sums, "ycode-linux-arm64-musl") == null);
    try std.testing.expect(expectedShaFor(sums, "ycode-nonexistent") == null);
    try std.testing.expectEqualStrings(
        "86f907c6d9491b8252e9e03759744daadee699f4dc305b20d383c0923af4bc89",
        expectedShaFor(sums, "ycode-windows-x64.exe").?,
    );
}

test "looksLikeVersion rejects junk" {
    try std.testing.expect(looksLikeVersion("0.2.0"));
    try std.testing.expect(looksLikeVersion("1.0.0-rc.1+meta"));
    try std.testing.expect(looksLikeVersion("0.2.0-dev.15+0ec3973"));
    try std.testing.expect(!looksLikeVersion(""));
    try std.testing.expect(!looksLikeVersion("latest"));
    try std.testing.expect(!looksLikeVersion("0.2.0; rm -rf /"));
    try std.testing.expect(!looksLikeVersion(".2.0"));
    // A trailing dot is not a release; be conservative and reject it.
    try std.testing.expect(!looksLikeVersion("0.2."));
}

test "dirName handles posix paths" {
    try std.testing.expectEqualStrings("/home/u/.local/bin", dirName("/home/u/.local/bin/ycode"));
    try std.testing.expectEqualStrings("/", dirName("/ycode"));
}
