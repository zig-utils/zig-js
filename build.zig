const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const tsan = b.option(bool, "tsan", "Build tests with ThreadSanitizer") orelse false;
    const owned_objc = b.option(bool, "owned-objc", "Use ZigJS Objective-C names for native embedders") orelse false;
    // Comptime size profile for embedded app runtimes (Craft, Stacks desktop/CLI).
    // Default keeps full test262/WASM/Intl conformance; `-Dslim=true` strips
    // ~8.6 MB of CLDR/DisplayNames/IANA tzdata, WebAssembly, and legacy CJK
    // TextDecoder tables while keeping full ES2025 core + UTF-8/16 + Fetch/URL/crypto.
    const slim = b.option(bool, "slim", "Disable heavy Intl/CLDR, Temporal/tzdata, WebAssembly, and legacy TextDecoder tables for compact app binaries") orelse false;
    const enable_intl = b.option(bool, "intl", "Include full Intl/CLDR locale and formatting tables") orelse !slim;
    const enable_wasm = b.option(bool, "wasm", "Include the WebAssembly engine and JS API") orelse !slim;
    const enable_temporal = b.option(bool, "temporal", "Include Temporal and IANA timezone transition tables") orelse !slim;
    const enable_legacy_encodings = b.option(bool, "legacy-encodings", "Include WHATWG legacy single-byte and CJK TextDecoder tables") orelse !slim;
    const engine_options = b.addOptions();
    engine_options.addOption(bool, "enable_intl", enable_intl);
    engine_options.addOption(bool, "enable_wasm", enable_wasm);
    engine_options.addOption(bool, "enable_temporal", enable_temporal);
    engine_options.addOption(bool, "enable_legacy_encodings", enable_legacy_encodings);
    const home_tool = b.option([]const u8, "home-tool", "Path to Home's native JS/TS repository-tool runner") orelse
        b.graph.environ_map.get("HOME_TOOL") orelse blk: {
        const home_dir = b.graph.environ_map.get("HOME") orelse break :blk "home-tool";
        break :blk b.pathJoin(&.{ home_dir, "Code", "Home", "lang", "zig-out", "bin", "home-tool" });
    };

    // Repository dependency policy (#462). The Zig executable reads the checked
    // inventory and audits the working tree without Python, Node, or network
    // access, so an unclassified edge fails before it can become precedent.
    const dependency_audit = b.addExecutable(.{
        .name = "dependency-audit",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/dependency_audit.zig"),
            .target = target,
            .optimize = std.builtin.OptimizeMode.debug,
        }),
    });
    const run_dependency_audit = b.addRunArtifact(dependency_audit);
    run_dependency_audit.setCwd(b.path("."));
    const dependency_audit_step = b.step("dependency-audit", "Reject unclassified dependency, link, fetch, and tooling edges");
    dependency_audit_step.dependOn(&run_dependency_audit.step);
    const dependency_audit_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/dependency_audit.zig"),
            .target = target,
            .optimize = std.builtin.OptimizeMode.debug,
        }),
    });
    const run_dependency_audit_tests = b.addRunArtifact(dependency_audit_tests);
    dependency_audit_step.dependOn(&run_dependency_audit_tests.step);

    // Production OS-thread ownership is a closed, machine-readable boundary
    // (#978). Any new resource class or direct spawn must update the reviewed
    // inventory before it can silently bypass #502's future coordinator.
    const runtime_thread_audit = b.addExecutable(.{
        .name = "runtime-thread-audit",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/runtime_thread_audit.zig"),
            .target = target,
            .optimize = std.builtin.OptimizeMode.debug,
        }),
    });
    const run_runtime_thread_audit = b.addRunArtifact(runtime_thread_audit);
    run_runtime_thread_audit.setCwd(b.path("."));
    const runtime_thread_audit_step = b.step("runtime-thread-audit", "Audit every production engine-created OS thread");
    runtime_thread_audit_step.dependOn(&run_runtime_thread_audit.step);

    // Independent suites remain explicit operator inputs outside the tree. This
    // offline gate validates their exact source/file pins, license/applicability
    // decisions, adapter limits, and per-run engine identity contract (#504).
    const independent_suite_audit = b.addExecutable(.{
        .name = "independent-suite-audit",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/independent_suite_inventory.zig"),
            .target = target,
            .optimize = std.builtin.OptimizeMode.debug,
        }),
    });
    const run_independent_suite_audit = b.addRunArtifact(independent_suite_audit);
    run_independent_suite_audit.setCwd(b.path("."));
    const independent_suite_checkout = b.option([]const u8, "independent-suite-checkout", "Out-of-tree suite checkout to verify offline");
    const independent_suite_id = b.option([]const u8, "independent-suite-id", "Pinned suite inventory id") orelse "octane-2-retired";
    if (independent_suite_checkout) |checkout| {
        run_independent_suite_audit.addArgs(&.{
            "--verify-checkout",
            independent_suite_id,
            checkout,
        });
    }
    const independent_suite_audit_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/independent_suite_inventory.zig"),
            .target = target,
            .optimize = std.builtin.OptimizeMode.debug,
        }),
    });
    const run_independent_suite_audit_tests = b.addRunArtifact(independent_suite_audit_tests);
    run_independent_suite_audit_tests.setCwd(b.path("."));
    const independent_suite_audit_step = b.step("independent-suite-audit", "Validate pinned out-of-tree suite and engine inventory");
    independent_suite_audit_step.dependOn(&run_independent_suite_audit.step);
    independent_suite_audit_step.dependOn(&run_independent_suite_audit_tests.step);

    // Offline documentation integrity gate (#497). Keep the executable and its
    // malformed-input tests on the same step so CI never runs an untested parser.
    const docs_link_check = b.addExecutable(.{
        .name = "docs-link-check",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/docs_link_check.zig"),
            .target = target,
            .optimize = std.builtin.OptimizeMode.debug,
        }),
    });
    const run_docs_link_check = b.addRunArtifact(docs_link_check);
    run_docs_link_check.setCwd(b.path("."));
    const docs_link_check_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/docs_link_check.zig"),
            .target = target,
            .optimize = std.builtin.OptimizeMode.debug,
        }),
    });
    const run_docs_link_check_tests = b.addRunArtifact(docs_link_check_tests);
    run_docs_link_check_tests.setCwd(b.path("."));
    const docs_link_check_step = b.step("docs-link-check", "Verify documentation links and sidebar entries offline");
    docs_link_check_step.dependOn(&run_docs_link_check.step);
    docs_link_check_step.dependOn(&run_docs_link_check_tests.step);

    // What the registry receives: the `.paths` of build.zig.zon without the unit
    // tests, which never run for a consumer. CI builds its package consumer from
    // the same directory the release uploads.
    const package_source = b.addExecutable(.{
        .name = "package-source",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/package_source.zig"),
            .target = target,
            .optimize = std.builtin.OptimizeMode.debug,
        }),
    });
    const run_package_source = b.addRunArtifact(package_source);
    run_package_source.setCwd(b.path("."));
    run_package_source.has_side_effects = true;
    run_package_source.addPassthruArgs();
    const package_source_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/package_source.zig"),
            .target = target,
            .optimize = std.builtin.OptimizeMode.debug,
        }),
    });
    const run_package_source_tests = b.addRunArtifact(package_source_tests);
    run_package_source.step.dependOn(&run_package_source_tests.step);
    const package_step = b.step("package", "Assemble the published package in a new directory: zig build package -- <directory>");
    package_step.dependOn(&run_package_source.step);

    // The Linux process/proc observer is a standalone native platform tool.
    // Its harmless-child tests run with the unchanged dependency audit so a
    // new interpreter cannot silently re-enter the completed tool migration.
    const unit78_diagnostic = b.addExecutable(.{
        .name = "unit78-native-diagnostic",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/unit78_native_diagnostic.zig"),
            .target = target,
            .optimize = std.builtin.OptimizeMode.debug,
            .link_libc = true,
        }),
    });
    const install_unit78_diagnostic = b.addInstallArtifact(unit78_diagnostic, .{});
    const unit78_diagnostic_step = b.step("unit78-native-diagnostic", "Build the external native unit shard observer");
    unit78_diagnostic_step.dependOn(&install_unit78_diagnostic.step);
    const unit78_diagnostic_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/unit78_native_diagnostic.zig"),
            .target = target,
            .optimize = std.builtin.OptimizeMode.debug,
            .link_libc = true,
        }),
    });
    const run_unit78_diagnostic_tests = b.addRunArtifact(unit78_diagnostic_tests);
    const run_unit78_diagnostic_fixtures = b.addRunArtifact(unit78_diagnostic);
    run_unit78_diagnostic_fixtures.addArg("self-test");
    const unit78_diagnostic_test_step = b.step("unit78-native-diagnostic-test", "Verify bounded observer parsing and harmless owned children");
    unit78_diagnostic_test_step.dependOn(&run_unit78_diagnostic_tests.step);
    unit78_diagnostic_test_step.dependOn(&run_unit78_diagnostic_fixtures.step);
    dependency_audit_step.dependOn(&run_unit78_diagnostic_tests.step);
    dependency_audit_step.dependOn(&run_unit78_diagnostic_fixtures.step);

    // Homegrown regex engine, used to back JS RegExp.
    const regex_dep = b.dependency("zig_regex", .{ .target = target, .optimize = optimize });
    const regex_mod = regex_dep.module("regex");

    // Precise tracing GC (issue #1 Phase 7). Opt-in contexts route heap cells
    // through it; src/gc.zig supplies the engine binding. See P7-gc-design.md.
    const gc_dep = b.dependency("zig_gc", .{ .target = target, .optimize = optimize });
    const gc_mod = gc_dep.module("gc");
    if (tsan) {
        regex_mod.sanitize_thread = true;
        gc_mod.sanitize_thread = true;
    }

    // The importable module: `@import("js")` once a consumer adds this package.
    // The engine calls libc itself, so each of its roots says so rather than
    // relying on a dependency to link it.
    const mod = b.addModule("js", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .link_libc = true,
        .imports = &.{
            .{ .name = "regex", .module = regex_mod },
            .{ .name = "gc", .module = gc_mod },
        },
    });
    if (tsan) mod.sanitize_thread = true;

    const executable_memory_os = target.result.os.tag;
    const hosted_values = b.addExecutable(.{
        .name = "hosted-values-test",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/hosted_values.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "js", .module = mod }},
        }),
    });
    const run_hosted_values = b.addRunArtifact(hosted_values);
    const hosted_values_step = b.step("test-hosted-values", "Exercise retained host calls, GC and typed-buffer ownership through the public Zig API");
    hosted_values_step.dependOn(&run_hosted_values.step);

    // `Date` in the process zone. The default build answers from its own IANA
    // tables and a slim one from libc, so CI runs this against both.
    const local_time = b.addExecutable(.{
        .name = "local-time-test",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/local_time.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{.{ .name = "js", .module = mod }},
        }),
    });
    const run_local_time = b.addRunArtifact(local_time);
    run_local_time.setEnvironmentVariable("TZ", "Europe/Berlin");
    const local_time_step = b.step("test-local-time", "Run Date in a zone with daylight saving (add -Dslim=true for the libc path)");
    local_time_step.dependOn(&run_local_time.step);

    const executable_memory_arch = target.result.cpu.arch;
    const executable_memory_target =
        (executable_memory_os == .macos and executable_memory_arch == .aarch64) or
        (executable_memory_os == .linux and
            (executable_memory_arch == .aarch64 or executable_memory_arch == .x86_64));
    if (executable_memory_target) {
        const executable_memory_wx_fixture = b.addExecutable(.{
            .name = "executable-memory-wx",
            .root_module = b.createModule(.{
                .root_source_file = b.path("tests/executable_memory_wx.zig"),
                .target = target,
                .optimize = optimize,
                .imports = &.{.{ .name = "js", .module = mod }},
            }),
        });
        const run_executable_memory_wx_fixture = b.addRunArtifact(executable_memory_wx_fixture);
        run_executable_memory_wx_fixture.has_side_effects = true;
        const executable_memory_wx_step = b.step(
            "executable-memory-wx-test",
            "Prove writable mappings are non-executable and published mappings are immutable",
        );
        executable_memory_wx_step.dependOn(&run_executable_memory_wx_fixture.step);
    }

    // A static library exposing the implemented C API symbols. Some names are
    // JavaScriptCore-shaped for embedding convenience, but pre-stabilization API
    // cleanup should prefer clear zig-js semantics over inert compatibility shims.
    const lib = b.addLibrary(.{
        .linkage = .static,
        .name = "zig-js",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/c_api.zig"),
            .target = target,
            .optimize = optimize,
            // Keep the shipped library and the primary unit root on the same
            // libc configuration; tests must exercise the shipped branch.
            .link_libc = true,
            .sanitize_thread = tsan,
            .imports = &.{
                .{ .name = "regex", .module = regex_mod },
                .{ .name = "gc", .module = gc_mod },
            },
        }),
    });

    // Opt-in LLDB/GDB JIT-loader fixture (#501). This executable deliberately
    // selects the process-global registration adapter; the embeddable library
    // itself remains free of those host-owned symbols.
    const native_observability_lldb_fixture = b.addExecutable(.{
        .name = "native-observability-lldb",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/native_observability_lldb.zig"),
            .target = target,
            .optimize = std.builtin.OptimizeMode.debug,
            // LLDB scans the linked symbol table for the GDB-JIT globals.
            // A debug map also contributes an undefined descriptor row, which
            // makes its address selection nondeterministic; the generated
            // artifact still carries the JavaScript DWARF this gate inspects.
            .strip = true,
            .imports = &.{.{ .name = "js", .module = mod }},
        }),
    });
    const install_native_observability_lldb_fixture = b.addInstallArtifact(native_observability_lldb_fixture, .{});
    const native_observability_lldb_fixture_step = b.step(
        "native-observability-lldb-fixture",
        "Build the opt-in LLDB/GDB native-symbol publication fixture",
    );
    native_observability_lldb_fixture_step.dependOn(&install_native_observability_lldb_fixture.step);
    if (target.result.os.tag == .macos) {
        const run_lldb_jit_registration_test = b.addSystemCommand(&.{
            "/usr/bin/lldb",
            "--batch",
            "-o",
            "settings set plugin.jit-loader.gdb.enable on",
            "-o",
            "breakpoint set --name main",
            "-o",
            "run",
            "-o",
            "breakpoint delete 1",
            "-o",
            "breakpoint set --name zig_js_baseline_1_observedBaseline",
            "-o",
            "continue",
            "-o",
            "script frame = lldb.debugger.GetSelectedTarget().GetProcess().GetSelectedThread().GetFrameAtIndex(0); assert frame.GetFunctionName() == 'zig_js_baseline_1_observedBaseline'; address = frame.GetPCAddress(); assert address.GetSection().GetName() == '__text'; assert address.GetOffset() == 0",
            "-o",
            "script frame = lldb.debugger.GetSelectedTarget().GetProcess().GetSelectedThread().GetFrameAtIndex(0); target = lldb.debugger.GetSelectedTarget(); module = frame.GetModule(); assert module.GetNumCompileUnits() == 1; unit = module.GetCompileUnitAtIndex(0); entries = [unit.GetLineEntryAtIndex(i) for i in range(unit.GetNumLineEntries()) if unit.GetLineEntryAtIndex(i).IsValid()]; assert entries; assert all(entry.GetFileSpec().GetFilename() == 'native-observability-fixture.js' for entry in entries); assert any(entry.GetLine() == 23 and entry.GetColumn() > 0 for entry in entries); assert min(entry.GetStartAddress().GetLoadAddress(target) for entry in entries) > frame.GetPCAddress().GetLoadAddress(target)",
            "-o",
            "breakpoint set --address '$pc + 8'",
            "-o",
            "continue",
            "-o",
            "script thread = lldb.debugger.GetSelectedTarget().GetProcess().GetSelectedThread(); assert thread.GetNumFrames() > 1; caller = thread.GetFrameAtIndex(1); assert caller.IsValid(); assert caller.GetModule().GetFileSpec().GetFilename() == 'native-observability-lldb'",
            "-o",
            "breakpoint set --file native-observability-fixture.js --line 23",
            "-o",
            "breakpoint delete 2 3",
            "-o",
            "continue",
            "-o",
            "script frame = lldb.debugger.GetSelectedTarget().GetProcess().GetSelectedThread().GetFrameAtIndex(0); line = frame.GetLineEntry(); assert line.IsValid(); assert line.GetFileSpec().GetFilename() == 'native-observability-fixture.js'; assert line.GetLine() == 23; assert line.GetColumn() > 0",
            "-o",
            "breakpoint delete 4",
            "-o",
            "breakpoint set --name zig_js_optimizer_2_observedOptimizer",
            "-o",
            "continue",
            "-o",
            "script frame = lldb.debugger.GetSelectedTarget().GetProcess().GetSelectedThread().GetFrameAtIndex(0); assert frame.GetFunctionName() == 'zig_js_optimizer_2_observedOptimizer'; target = lldb.debugger.GetSelectedTarget(); module = frame.GetModule(); assert module.GetNumCompileUnits() == 1; unit = module.GetCompileUnitAtIndex(0); entries = [unit.GetLineEntryAtIndex(i) for i in range(unit.GetNumLineEntries()) if unit.GetLineEntryAtIndex(i).IsValid()]; assert entries; assert all(entry.GetFileSpec().GetFilename() == 'native-observability-fixture.js' for entry in entries); assert any(entry.GetLine() == 27 and entry.GetColumn() > 0 for entry in entries); assert min(entry.GetStartAddress().GetLoadAddress(target) for entry in entries) > frame.GetPCAddress().GetLoadAddress(target)",
            "-o",
            "breakpoint set --file native-observability-fixture.js --line 27",
            "-o",
            "breakpoint delete 5",
            "-o",
            "continue",
            "-o",
            "script frame = lldb.debugger.GetSelectedTarget().GetProcess().GetSelectedThread().GetFrameAtIndex(0); line = frame.GetLineEntry(); assert frame.GetFunctionName() == 'zig_js_optimizer_2_observedOptimizer'; assert line.IsValid(); assert line.GetFileSpec().GetFilename() == 'native-observability-fixture.js'; assert line.GetLine() == 27; assert line.GetColumn() > 0",
            "-o",
            "breakpoint delete 6",
            "-o",
            "breakpoint set --name native_observability_after_unregister",
            "-o",
            "continue",
            "-o",
            "script frame = lldb.debugger.GetSelectedTarget().GetProcess().GetSelectedThread().GetFrameAtIndex(0); assert frame.GetFunctionName().endswith('native_observability_after_unregister'); target = lldb.debugger.GetSelectedTarget(); assert target.FindFunctions('zig_js_baseline_1_observedBaseline').GetSize() == 0; assert target.FindFunctions('zig_js_optimizer_2_observedOptimizer').GetSize() == 0",
            "-o",
            "continue",
            "--",
        });
        run_lldb_jit_registration_test.addFileArg(native_observability_lldb_fixture.getEmittedBin());
        run_lldb_jit_registration_test.has_side_effects = true;
        const lldb_jit_registration_test_step = b.step(
            "native-observability-lldb-test",
            "Validate exact generated-code registration with the real LLDB JIT loader",
        );
        lldb_jit_registration_test_step.dependOn(&run_lldb_jit_registration_test.step);

        const native_observability_signal_fixture = b.addExecutable(.{
            .name = "native-observability-signal",
            .root_module = b.createModule(.{
                .root_source_file = b.path("tests/native_observability_signal.zig"),
                .target = target,
                .optimize = optimize,
                .link_libc = true,
                .sanitize_thread = tsan,
                .imports = &.{.{ .name = "js", .module = mod }},
            }),
        });
        const run_native_observability_signal_fixture = b.addRunArtifact(native_observability_signal_fixture);
        run_native_observability_signal_fixture.has_side_effects = true;
        const native_observability_signal_test_step = b.step(
            "native-observability-signal-test",
            "Sample and resolve a production-generated JavaScript PC from a POSIX signal handler",
        );
        native_observability_signal_test_step.dependOn(&run_native_observability_signal_fixture.step);

        const run_native_observability_crash_fixture = b.addRunArtifact(native_observability_signal_fixture);
        run_native_observability_crash_fixture.addArg("--crash-parent");
        run_native_observability_crash_fixture.has_side_effects = true;
        const native_observability_crash_test_step = b.step(
            "native-observability-crash-test",
            "Transport exact generated-code identity through a fatal POSIX signal handler",
        );
        native_observability_crash_test_step.dependOn(&run_native_observability_crash_fixture.step);
    }

    const private_abi_consumer = b.option(
        []const u8,
        "private-abi-consumer",
        "Private ABI tag layout to compile: home or bun",
    ) orelse "home";
    const private_abi_is_bun = if (std.mem.eql(u8, private_abi_consumer, "home"))
        false
    else if (std.mem.eql(u8, private_abi_consumer, "bun"))
        true
    else
        std.debug.panic("unknown private-abi-consumer '{s}'; expected home or bun", .{private_abi_consumer});
    const private_abi_options = b.addOptions();
    private_abi_options.addOption(bool, "is_bun", private_abi_is_bun);
    mod.addOptions("private_abi_options", private_abi_options);
    mod.addOptions("engine_options", engine_options);
    lib.root_module.addOptions("private_abi_options", private_abi_options);
    lib.root_module.addOptions("engine_options", engine_options);

    // Focused Home and Bun fixtures may run together. Compile the opposite
    // private-tag profile once so neither fixture inherits the command-line
    // profile intended for the installed library.
    const fixture_private_abi_options = b.addOptions();
    fixture_private_abi_options.addOption(bool, "is_bun", !private_abi_is_bun);
    const fixture_private_lib = b.addLibrary(.{
        .linkage = .static,
        .name = if (private_abi_is_bun) "zig-js-private-home" else "zig-js-private-bun",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/c_api.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .sanitize_thread = tsan,
            .imports = &.{
                .{ .name = "regex", .module = regex_mod },
                .{ .name = "gc", .module = gc_mod },
            },
        }),
    });
    fixture_private_lib.root_module.addOptions("private_abi_options", fixture_private_abi_options);
    fixture_private_lib.root_module.addOptions("engine_options", engine_options);
    const home_private_lib = if (private_abi_is_bun) fixture_private_lib else lib;
    const bun_private_lib = if (private_abi_is_bun) lib else fixture_private_lib;

    // Home's repository-tool runtime links this public archive, while the full
    // macOS install uses that runtime to append the Objective-C bridge objects.
    // Keep the raw C archive as an explicit bootstrap producer so a clean host
    // can build Home without requiring Home to have already packaged zig-js.
    const install_home_tool_bootstrap_lib = b.addInstallArtifact(lib, .{});
    const home_tool_bootstrap_step = b.step(
        "home-tool-bootstrap",
        "Install the unbridged public C archive needed to build Home's repository tool",
    );
    home_tool_bootstrap_step.dependOn(&install_home_tool_bootstrap_lib.step);

    var installed_library: ?std.Build.LazyPath = null;
    var objc_bridge_object: ?std.Build.LazyPath = null;
    var objc_dispatch_object: ?*std.Build.Step.Compile = null;
    if (target.result.os.tag == .macos) {
        const dispatch = b.addObject(.{
            .name = "zig-js-objc-dispatch",
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/objc_abi_dispatch.zig"),
                .target = target,
                .optimize = optimize,
                .sanitize_thread = tsan,
            }),
        });
        switch (target.result.cpu.arch) {
            .aarch64 => dispatch.root_module.addAssemblyFile(b.path("src/objc_abi_aarch64.S")),
            .x86_64 => dispatch.root_module.addAssemblyFile(b.path("src/objc_abi_x86_64.S")),
            else => std.debug.panic("Objective-C bridge supports only macOS AArch64 and x86-64", .{}),
        }
        objc_dispatch_object = dispatch;

        const compile_objc_bridge = b.addSystemCommand(&.{
            "xcrun",      "--sdk",    "macosx",                         "clang",
            "-fobjc-arc", "-fblocks", "-Wno-incomplete-implementation",
        });
        compile_objc_bridge.addArgs(&.{
            "-arch",
            switch (target.result.cpu.arch) {
                .aarch64 => "arm64",
                .x86_64 => "x86_64",
                else => unreachable,
            },
        });
        if (optimize != .debug) compile_objc_bridge.addArg("-O2");
        if (tsan) compile_objc_bridge.addArg("-fsanitize=thread");
        compile_objc_bridge.addPrefixedDirectoryArg("-I", b.path("include"));
        for ([_][]const u8{
            "include/ZigJS.h",
            "include/module.modulemap",
            "include/JavaScriptCore/JavaScript.h",
            "include/JavaScriptCore/JavaScriptCore.h",
            "include/JavaScriptCore/JSBase.h",
            "include/JavaScriptCore/JSContext.h",
            "include/JavaScriptCore/JSContextRef.h",
            "include/JavaScriptCore/JSExport.h",
            "include/JavaScriptCore/JSManagedValue.h",
            "include/JavaScriptCore/JSObjectRef.h",
            "include/JavaScriptCore/JSStringRef.h",
            "include/JavaScriptCore/JSTypedArray.h",
            "include/JavaScriptCore/JSValue.h",
            "include/JavaScriptCore/JSValueRef.h",
            "include/JavaScriptCore/JSVirtualMachine.h",
            "include/JavaScriptCore/WebKitAvailability.h",
            "include/zig-js/Extensions.h",
            "include/zig-js/FetchHeadersBridge.h",
        }) |header_path| {
            compile_objc_bridge.addFileInput(b.path(header_path));
        }
        if (owned_objc) {
            compile_objc_bridge.addArg("-include");
            compile_objc_bridge.addFileArg(b.path("include/ZigJS.h"));
        }
        compile_objc_bridge.addArg("-c");
        compile_objc_bridge.addFileArg(b.path("src/objc_bridge.m"));
        compile_objc_bridge.addArg("-o");
        objc_bridge_object = compile_objc_bridge.addOutputFileArg("objc_bridge.o");

        const swift_step = b.step("test-swift-embedding", "Exercise owned Swift context names, native blocks, and Promise checkpoints");
        if (owned_objc) {
            const swift_host = b.addSystemCommand(&.{ "xcrun", "swiftc", "-I" });
            swift_host.addDirectoryArg(b.path("include"));
            if (tsan) swift_host.addArg("-sanitize=thread");
            swift_host.addFileArg(b.path("tests/swift_embedding.swift"));
            swift_host.addFileArg(objc_bridge_object.?);
            swift_host.addArtifactArg(dispatch);
            swift_host.addArtifactArg(lib);
            swift_host.addArgs(&.{ "-framework", "Foundation", "-o" });
            const host = swift_host.addOutputFileArg("swift-embedding");
            const run_host = b.addSystemCommand(&.{"env"});
            run_host.addFileArg(host);
            swift_step.dependOn(&run_host.step);
        } else {
            swift_step.dependOn(&b.addFail("test-swift-embedding requires -Downed-objc=true").step);
        }

        const merge_library = b.addSystemCommand(&.{ "/usr/bin/env", home_tool, "run", "tools/merge-static-library.ts" });
        installed_library = merge_library.addOutputFileArg("libzig-js.a");
        merge_library.addArtifactArg(lib);
        merge_library.addFileArg(objc_bridge_object.?);
        merge_library.addArtifactArg(objc_dispatch_object.?);
        b.getInstallStep().dependOn(&b.addInstallLibFile(installed_library.?, "libzig-js.a").step);
    } else {
        b.installArtifact(lib);
    }
    b.getInstallStep().dependOn(&b.addInstallDirectory(.{
        .source_dir = b.path("include"),
        .install_dir = .header,
        .install_subdir = "",
        .exclude_extensions = &.{".DS_Store"},
    }).step);

    // Pinned public-C declaration/export drift gate plus small real-host ABI
    // checks. These stay separate from the world-sized Zig unit-test artifact.
    const c_api_audit_cmd = b.addSystemCommand(&.{
        "/usr/bin/env",
        home_tool,
        "run",
        "tools/verify-c-api.ts",
    });
    const c_api_audit_step = b.step("c-api-audit", "Verify pinned JSC declarations, inventory, and Zig exports");
    c_api_audit_step.dependOn(&c_api_audit_cmd.step);

    const home_public_abi_profile = b.option(
        []const u8,
        "home-public-abi-profile",
        "Exact supported Home public C ABI profile ID",
    ) orelse "home-public-c-7ed99c02";
    const home_public_abi_audit_cmd = b.addSystemCommand(&.{
        "/usr/bin/env",
        home_tool,
        "run",
        "tools/verify-abi-profile.ts",
        "--profile",
        home_public_abi_profile,
    });
    const home_source_root = b.option([]const u8, "home-source-root", "Optional pinned Home checkout to verify");
    if (home_source_root) |root| {
        home_public_abi_audit_cmd.addArgs(&.{ "--home-root", root });
    }
    const home_public_abi_audit_step = b.step(
        "home-public-abi-audit",
        "Verify the revision-pinned Home public C consumer profile",
    );
    home_public_abi_audit_step.dependOn(&home_public_abi_audit_cmd.step);

    const home_private_abi_audit_cmd = b.addSystemCommand(&.{
        "/usr/bin/env",
        home_tool,
        "run",
        "tools/private-abi.ts",
        "--consumer",
        "home",
        "--profile",
        b.option([]const u8, "home-private-abi-profile", "Exact supported Home private ABI profile ID") orelse "home-private-7ed99c02",
    });
    if (home_source_root) |root| home_private_abi_audit_cmd.addArgs(&.{ "--home-root", root });
    const home_private_abi_audit_step = b.step(
        "home-private-abi-audit",
        "Verify the pinned Home private extern-fn inventory",
    );
    home_private_abi_audit_step.dependOn(&home_private_abi_audit_cmd.step);

    const bun_private_abi_audit_cmd = b.addSystemCommand(&.{
        "/usr/bin/env",
        home_tool,
        "run",
        "tools/private-abi.ts",
        "--consumer",
        "bun",
    });
    const bun_source_root = b.option([]const u8, "bun-source-root", "Optional pinned Bun checkout to verify");
    if (bun_source_root) |root| {
        bun_private_abi_audit_cmd.addArgs(&.{ "--bun-root", root });
    }
    const bun_private_abi_audit_step = b.step(
        "bun-private-abi-audit",
        "Verify the pinned Bun core private extern-fn inventory",
    );
    bun_private_abi_audit_step.dependOn(&bun_private_abi_audit_cmd.step);

    const private_abi_scanner_test = b.addSystemCommand(&.{ "/usr/bin/env", home_tool, "run", "tools/private-abi.ts", "--self-test" });
    home_private_abi_audit_step.dependOn(&private_abi_scanner_test.step);
    bun_private_abi_audit_step.dependOn(&private_abi_scanner_test.step);

    const private_jstype_abi_audit_cmd = b.addSystemCommand(&.{
        "/usr/bin/env",
        home_tool,
        "run",
        "tools/private-jstype-abi.ts",
    });
    if (home_source_root) |root| {
        if (bun_source_root) |bun_root| {
            private_jstype_abi_audit_cmd.addArgs(&.{ "--home-root", root, "--bun-root", bun_root });
        }
    }
    const private_jstype_abi_audit_step = b.step(
        "private-jstype-abi-audit",
        "Verify pinned Home and Bun private JSType layouts",
    );
    private_jstype_abi_audit_step.dependOn(&private_jstype_abi_audit_cmd.step);

    const objc_api_audit_cmd = b.addSystemCommand(&.{
        "/usr/bin/env",
        home_tool,
        "run",
        "tools/verify-objc-api.ts",
    });
    const objc_api_audit_step = b.step("objc-api-audit", "Verify the pinned Objective-C JSC inventory");
    objc_api_audit_step.dependOn(&objc_api_audit_cmd.step);
    if (target.result.os.tag == .macos) {
        const objc_arch = if (target.result.cpu.arch == .x86_64) "x86_64" else "arm64";
        const objc_header_smoke = b.addSystemCommand(&.{
            "xcrun",
            "--sdk",
            "macosx",
            "clang",
            "-arch",
            objc_arch,
            "-fsyntax-only",
            "-fobjc-arc",
            "-fblocks",
            "-Iinclude",
        });
        if (owned_objc) {
            objc_header_smoke.addArg("-include");
            objc_header_smoke.addFileArg(b.path("include/ZigJS.h"));
        }
        objc_header_smoke.addFileArg(b.path("tests/objc_api_headers_smoke.m"));
        objc_header_smoke.step.dependOn(&objc_api_audit_cmd.step);
        const objc_header_step = b.step("test-objc-api-headers", "Compile the Objective-C bridge headers on macOS");
        objc_header_step.dependOn(&objc_header_smoke.step);

        const objc_abi_dispatch_smoke = b.addExecutable(.{
            .name = "objc-abi-dispatch-smoke",
            .root_module = b.createModule(.{
                .target = target,
                .optimize = optimize,
                .link_libc = true,
                .sanitize_thread = tsan,
            }),
        });
        objc_abi_dispatch_smoke.root_module.addCSourceFile(.{
            .file = b.path("tests/objc_abi_dispatch_smoke.m"),
            .flags = &.{"-fobjc-arc"},
        });
        objc_abi_dispatch_smoke.root_module.addIncludePath(b.path("src"));
        objc_abi_dispatch_smoke.root_module.addObjectFile(objc_dispatch_object.?.getEmittedBin());
        objc_abi_dispatch_smoke.root_module.linkFramework("Foundation", .{});
        const run_objc_abi_dispatch_smoke = b.addRunArtifact(objc_abi_dispatch_smoke);
        const objc_abi_dispatch_step = b.step("test-objc-abi-dispatch", "Exercise owned Objective-C ABI register, stack, aggregate, exception, and reentry lowering");
        objc_abi_dispatch_step.dependOn(&run_objc_abi_dispatch_smoke.step);

        const objc_abi_benchmark = b.addExecutable(.{
            .name = "objc-abi-benchmark",
            .root_module = b.createModule(.{
                .target = target,
                .optimize = std.builtin.OptimizeMode.fast,
                .link_libc = true,
                .sanitize_thread = tsan,
            }),
        });
        objc_abi_benchmark.root_module.addCSourceFile(.{
            .file = b.path("bench/objc_abi_dispatch.m"),
            .flags = if (owned_objc)
                &.{ "-fobjc-arc", "-fblocks", "-include", "include/ZigJS.h" }
            else
                &.{ "-fobjc-arc", "-fblocks" },
        });
        objc_abi_benchmark.root_module.addIncludePath(b.path("include"));
        objc_abi_benchmark.root_module.addObjectFile(installed_library.?);
        objc_abi_benchmark.root_module.linkFramework("Foundation", .{});
        const install_objc_abi_benchmark = b.addInstallArtifact(objc_abi_benchmark, .{});
        const objc_abi_benchmark_bin_step = b.step("objc-abi-benchmark-bin", "Build the focused Objective-C block/JSExport dispatcher benchmark");
        objc_abi_benchmark_bin_step.dependOn(&install_objc_abi_benchmark.step);
        const run_objc_abi_benchmark = b.addRunArtifact(objc_abi_benchmark);
        run_objc_abi_benchmark.addArgs(&.{ "single", "block", "200000", "1" });
        const objc_abi_benchmark_step = b.step("objc-abi-benchmark", "Run the focused Objective-C dispatcher benchmark");
        objc_abi_benchmark_step.dependOn(&run_objc_abi_benchmark.step);

        const objc_runtime_smoke = b.addExecutable(.{
            .name = "objc-api-runtime-smoke",
            .root_module = b.createModule(.{
                .target = target,
                .optimize = optimize,
                .link_libc = true,
                .sanitize_thread = tsan,
            }),
        });
        objc_runtime_smoke.root_module.addCSourceFile(.{
            .file = b.path("tests/objc_api_runtime_smoke.m"),
            .flags = if (owned_objc)
                &.{ "-fobjc-arc", "-fblocks", "-Wno-arc-retain-cycles", "-include", "include/ZigJS.h" }
            else
                &.{ "-fobjc-arc", "-fblocks", "-Wno-arc-retain-cycles" },
        });
        objc_runtime_smoke.root_module.addIncludePath(b.path("include"));
        objc_runtime_smoke.root_module.addObjectFile(installed_library.?);
        objc_runtime_smoke.root_module.linkFramework("Foundation", .{});
        const run_objc_runtime_smoke = b.addRunArtifact(objc_runtime_smoke);
        run_objc_runtime_smoke.step.dependOn(&objc_api_audit_cmd.step);
        const objc_runtime_step = b.step("test-objc-api", "Compile, link, and run the Objective-C bridge host");
        objc_runtime_step.dependOn(&run_objc_runtime_smoke.step);

        const objc_lifetime_stress = b.addExecutable(.{
            .name = "objc-api-lifetime-stress",
            .root_module = b.createModule(.{
                .target = target,
                .optimize = optimize,
                .link_libc = true,
                .sanitize_thread = tsan,
            }),
        });
        objc_lifetime_stress.root_module.addCSourceFile(.{
            .file = b.path("tests/objc_api_lifetime_stress.m"),
            .flags = if (owned_objc)
                &.{ "-fobjc-arc", "-fblocks", "-Wno-arc-retain-cycles", "-Wno-objc-circular-container", "-include", "include/ZigJS.h" }
            else
                &.{ "-fobjc-arc", "-fblocks", "-Wno-arc-retain-cycles", "-Wno-objc-circular-container" },
        });
        objc_lifetime_stress.root_module.addIncludePath(b.path("include"));
        objc_lifetime_stress.root_module.addObjectFile(installed_library.?);
        objc_lifetime_stress.root_module.linkFramework("Foundation", .{});
        const run_objc_lifetime_stress = b.addRunArtifact(objc_lifetime_stress);
        run_objc_lifetime_stress.step.dependOn(&objc_api_audit_cmd.step);
        const objc_lifetime_step = b.step("test-objc-api-lifetime", "Stress Objective-C VM, wrapper, managed-reference, and autorelease teardown");
        objc_lifetime_step.dependOn(&run_objc_lifetime_stress.step);

        const objc_sanitized_stress = b.addSystemCommand(&.{
            "xcrun",                          "--sdk",                        "macosx",                 "clang",
            "-arch",                          objc_arch,                      "-fobjc-arc",             "-fblocks",
            "-Wno-arc-retain-cycles",         "-Wno-objc-circular-container", "-Wno-incomplete-implementation",
            "-fsanitize=address,undefined",
        });
        objc_sanitized_stress.addPrefixedDirectoryArg("-I", b.path("include"));
        if (owned_objc) {
            objc_sanitized_stress.addArg("-include");
            objc_sanitized_stress.addFileArg(b.path("include/ZigJS.h"));
        }
        objc_sanitized_stress.addFileArg(b.path("tests/objc_api_lifetime_stress.m"));
        objc_sanitized_stress.addFileArg(b.path("src/objc_bridge.m"));
        objc_sanitized_stress.addArtifactArg(lib);
        objc_sanitized_stress.addArtifactArg(objc_dispatch_object.?);
        objc_sanitized_stress.addArgs(&.{ "-framework", "Foundation", "-o" });
        const objc_sanitized_executable = objc_sanitized_stress.addOutputFileArg("objc-api-lifetime-sanitized");
        const run_objc_sanitized_stress = b.addSystemCommand(&.{"env"});
        run_objc_sanitized_stress.addFileArg(objc_sanitized_executable);
        const objc_sanitize_step = b.step("test-objc-api-sanitize", "Run Objective-C lifetime stress under ASan and UBSan");
        if (tsan) {
            objc_sanitize_step.dependOn(&b.addFail("test-objc-api-sanitize cannot be combined with -Dtsan=true (ASan and TSan conflict)").step);
        } else {
            objc_sanitize_step.dependOn(&run_objc_sanitized_stress.step);
        }

        const objc_leak_stress = b.addSystemCommand(&.{ "leaks", "-q", "--atExit", "--" });
        objc_leak_stress.addArtifactArg(objc_lifetime_stress);
        objc_leak_stress.step.dependOn(&objc_api_audit_cmd.step);
        const objc_leak_step = b.step("test-objc-api-leaks", "Run Objective-C lifetime stress under the macOS leak checker");
        objc_leak_step.dependOn(&objc_leak_stress.step);

        const objc_fault_injection = b.addSystemCommand(&.{
            "xcrun",                          "--sdk",                               "macosx", "clang", "-arch", objc_arch, "-fobjc-arc", "-fblocks",
            "-Wno-incomplete-implementation", "-DZJS_OBJC_BRIDGE_FAULT_INJECTION=1",
        });
        objc_fault_injection.addPrefixedDirectoryArg("-I", b.path("include"));
        if (owned_objc) {
            objc_fault_injection.addArg("-include");
            objc_fault_injection.addFileArg(b.path("include/ZigJS.h"));
        }
        objc_fault_injection.addFileArg(b.path("tests/objc_api_fault_injection.m"));
        objc_fault_injection.addFileArg(b.path("src/objc_bridge.m"));
        objc_fault_injection.addArtifactArg(lib);
        objc_fault_injection.addArtifactArg(objc_dispatch_object.?);
        objc_fault_injection.addArgs(&.{ "-framework", "Foundation", "-o" });
        const objc_fault_executable = objc_fault_injection.addOutputFileArg("objc-api-fault-injection");
        const run_objc_fault_injection = b.addSystemCommand(&.{"env"});
        run_objc_fault_injection.addFileArg(objc_fault_executable);
        const objc_fault_step = b.step("test-objc-api-faults", "Inject Objective-C bridge allocation and registration failures");
        objc_fault_step.dependOn(&run_objc_fault_injection.step);

        const objc_jsc_diff_cmd = b.addSystemCommand(&.{ "/usr/bin/env", home_tool, "run", "tools/objc-api-jsc-diff.ts" });
        objc_jsc_diff_cmd.addFileArg(installed_library.?);
        const objc_jsc_diff_step = b.step("objc-api-jsc-diff", "Compare Objective-C bridge behavior with pinned system JSC");
        objc_jsc_diff_step.dependOn(&objc_jsc_diff_cmd.step);

        const objc_evidence_step = b.step("test-objc-api-evidence", "Run the complete Objective-C bridge evidence matrix");
        objc_evidence_step.dependOn(&objc_header_smoke.step);
        objc_evidence_step.dependOn(&run_objc_abi_dispatch_smoke.step);
        objc_evidence_step.dependOn(&run_objc_runtime_smoke.step);
        objc_evidence_step.dependOn(&objc_jsc_diff_cmd.step);
        objc_evidence_step.dependOn(&run_objc_lifetime_stress.step);
        objc_evidence_step.dependOn(&run_objc_sanitized_stress.step);
        objc_evidence_step.dependOn(&objc_leak_stress.step);
        objc_evidence_step.dependOn(&run_objc_fault_injection.step);
    }

    const c_api_c_smoke = b.addExecutable(.{
        .name = "c-api-smoke-c",
        .root_module = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true, .sanitize_thread = tsan }),
    });
    c_api_c_smoke.root_module.addCSourceFile(.{ .file = b.path("tests/c_api_smoke.c") });
    c_api_c_smoke.root_module.addIncludePath(b.path("include"));
    c_api_c_smoke.root_module.linkLibrary(lib);
    const run_c_api_c_smoke = b.addRunArtifact(c_api_c_smoke);
    run_c_api_c_smoke.step.dependOn(&c_api_audit_cmd.step);

    const c_api_cpp_smoke = b.addExecutable(.{
        .name = "c-api-smoke-cpp",
        .root_module = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true, .link_libcpp = true, .sanitize_thread = tsan }),
    });
    c_api_cpp_smoke.root_module.addCSourceFile(.{ .file = b.path("tests/c_api_smoke.cpp") });
    c_api_cpp_smoke.root_module.addIncludePath(b.path("include"));
    c_api_cpp_smoke.root_module.linkLibrary(lib);
    const run_c_api_cpp_smoke = b.addRunArtifact(c_api_cpp_smoke);
    run_c_api_cpp_smoke.step.dependOn(&c_api_audit_cmd.step);

    // Latin-1 crosses the ABI only after `flat_storage_active` changed the stored
    // byte image, so the boundary must re-encode rather than borrow; the other C
    // hosts move ASCII only, where the two forms coincide.
    const c_api_latin1 = b.addExecutable(.{
        .name = "c-api-latin1",
        .root_module = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true, .sanitize_thread = tsan }),
    });
    c_api_latin1.root_module.addCSourceFile(.{ .file = b.path("tests/c_api_latin1.c") });
    c_api_latin1.root_module.addIncludePath(b.path("include"));
    c_api_latin1.root_module.linkLibrary(lib);
    const run_c_api_latin1 = b.addRunArtifact(c_api_latin1);
    run_c_api_latin1.step.dependOn(&c_api_audit_cmd.step);

    const c_api_inspector_smoke = b.addExecutable(.{
        .name = "c-api-inspector-smoke",
        .root_module = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true, .sanitize_thread = tsan }),
    });
    c_api_inspector_smoke.root_module.addCSourceFile(.{ .file = b.path("tests/c_api_inspector_smoke.c") });
    c_api_inspector_smoke.root_module.addIncludePath(b.path("include"));
    c_api_inspector_smoke.root_module.linkLibrary(lib);
    const run_c_api_inspector_smoke = b.addRunArtifact(c_api_inspector_smoke);
    run_c_api_inspector_smoke.step.dependOn(&c_api_audit_cmd.step);

    const c_api_test_step = b.step("test-c-api", "Compile, link, and run C and C++ public-ABI hosts");
    const value_brands_step = b.step("test-c-api-value-brands", "Verify native Promise/Proxy inspection without user code or Promise reactions");
    inline for (.{ "c", "cpp" }) |language| {
        const fixture = b.addExecutable(.{
            .name = "c-api-value-brands-" ++ language,
            .root_module = b.createModule(.{
                .target = target,
                .optimize = optimize,
                .link_libc = true,
                .link_libcpp = std.mem.eql(u8, language, "cpp"),
                .sanitize_thread = tsan,
            }),
        });
        fixture.root_module.addCSourceFile(.{ .file = b.path("tests/c_api_value_brands." ++ language) });
        fixture.root_module.addIncludePath(b.path("include"));
        fixture.root_module.linkLibrary(lib);
        const run_fixture = b.addRunArtifact(fixture);
        run_fixture.step.dependOn(&c_api_audit_cmd.step);
        value_brands_step.dependOn(&run_fixture.step);
        c_api_test_step.dependOn(&run_fixture.step);
    }
    const c_api_typed_array_offset = b.addExecutable(.{
        .name = "c-api-typed-array-offset",
        .root_module = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true, .sanitize_thread = tsan }),
    });
    c_api_typed_array_offset.root_module.addCSourceFile(.{ .file = b.path("tests/c_api_typed_array_offset.c") });
    c_api_typed_array_offset.root_module.addIncludePath(b.path("include"));
    c_api_typed_array_offset.root_module.linkLibrary(lib);
    const run_c_api_typed_array_offset = b.addRunArtifact(c_api_typed_array_offset);
    run_c_api_typed_array_offset.step.dependOn(&c_api_audit_cmd.step);
    const c_api_typed_array_offset_step = b.step("test-c-api-typed-array-offset", "Verify typed-array backing pointers and view offsets");
    c_api_typed_array_offset_step.dependOn(&run_c_api_typed_array_offset.step);
    c_api_test_step.dependOn(&run_c_api_typed_array_offset.step);
    const async_context_step = b.step("test-c-api-async-context", "Verify native async execution scopes, jobs and precise GC");
    const async_job_scope = b.addExecutable(.{
        .name = "async-context-job-scopes",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/async_context_scope_tests.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .sanitize_thread = tsan,
            .imports = &.{
                .{ .name = "regex", .module = regex_mod },
                .{ .name = "gc", .module = gc_mod },
            },
        }),
    });
    async_job_scope.root_module.addOptions("engine_options", engine_options);
    const run_async_job_scope = b.addRunArtifact(async_job_scope);
    async_context_step.dependOn(&run_async_job_scope.step);
    c_api_test_step.dependOn(&run_async_job_scope.step);
    inline for (.{ "c", "cpp" }) |language| {
        const fixture = b.addExecutable(.{
            .name = "c-api-async-context-" ++ language,
            .root_module = b.createModule(.{
                .target = target,
                .optimize = optimize,
                .link_libc = true,
                .link_libcpp = std.mem.eql(u8, language, "cpp"),
                .sanitize_thread = tsan,
            }),
        });
        fixture.root_module.addCSourceFile(.{ .file = b.path("tests/c_api_async_context." ++ language) });
        fixture.root_module.addIncludePath(b.path("include"));
        fixture.root_module.linkLibrary(lib);
        const run_fixture = b.addRunArtifact(fixture);
        run_fixture.step.dependOn(&c_api_audit_cmd.step);
        async_context_step.dependOn(&run_fixture.step);
        c_api_test_step.dependOn(&run_fixture.step);
    }
    const c_api_rejections = b.addExecutable(.{
        .name = "c-api-rejections",
        .root_module = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true, .sanitize_thread = tsan }),
    });
    c_api_rejections.root_module.addCSourceFile(.{ .file = b.path("tests/c_api_rejections.c") });
    c_api_rejections.root_module.addIncludePath(b.path("include"));
    c_api_rejections.root_module.linkLibrary(lib);
    const run_c_api_rejections = b.addRunArtifact(c_api_rejections);
    run_c_api_rejections.step.dependOn(&c_api_audit_cmd.step);
    const c_api_rejections_step = b.step("test-c-api-rejections", "Verify the opt-in host rejection checkpoint");
    c_api_rejections_step.dependOn(&run_c_api_rejections.step);
    c_api_test_step.dependOn(&run_c_api_rejections.step);
    c_api_test_step.dependOn(&run_c_api_c_smoke.step);
    c_api_test_step.dependOn(&run_c_api_latin1.step);
    c_api_test_step.dependOn(&run_c_api_cpp_smoke.step);
    c_api_test_step.dependOn(&run_c_api_inspector_smoke.step);

    const c_api_inherited_host_get = b.addExecutable(.{
        .name = "c-api-inherited-host-get",
        .root_module = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true, .sanitize_thread = tsan }),
    });
    c_api_inherited_host_get.root_module.addCSourceFile(.{ .file = b.path("tests/c_api_inherited_host_get.c") });
    c_api_inherited_host_get.root_module.addIncludePath(b.path("include"));
    c_api_inherited_host_get.root_module.linkLibrary(lib);
    const run_c_api_inherited_host_get = b.addRunArtifact(c_api_inherited_host_get);
    run_c_api_inherited_host_get.step.dependOn(&c_api_audit_cmd.step);
    c_api_test_step.dependOn(&run_c_api_inherited_host_get.step);
    const c_api_inherited_host_get_step = b.step("test-c-api-inherited-host-get", "Verify observable host gets before inherited properties");
    c_api_inherited_host_get_step.dependOn(&run_c_api_inherited_host_get.step);

    inline for (.{
        .{ "call-checkpoints", "c_api_call_checkpoints.c", "Verify outer C function call job checkpoints and completions" },
        .{ "call-checkpoint-gc", "c_api_call_checkpoint_gc.c", "Verify C call completion roots during real checkpoint GC" },
        .{ "reentrant-scripts", "c_api_reentrant_scripts.c", "Verify nested public Script completion, job order and scope" },
        .{ "reentrant-timers", "c_api_reentrant_timers.c", "Verify nested Script timer checkpoint ownership" },
    }) |fixture_spec| {
        const fixture = b.addExecutable(.{
            .name = "c-api-" ++ fixture_spec[0],
            .root_module = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true, .sanitize_thread = tsan }),
        });
        fixture.root_module.addCSourceFile(.{ .file = b.path("tests/" ++ fixture_spec[1]) });
        fixture.root_module.addIncludePath(b.path("include"));
        fixture.root_module.linkLibrary(lib);
        const run_fixture = b.addRunArtifact(fixture);
        run_fixture.step.dependOn(&c_api_audit_cmd.step);
        const fixture_step = b.step("test-c-api-" ++ fixture_spec[0], fixture_spec[2]);
        fixture_step.dependOn(&run_fixture.step);
        c_api_test_step.dependOn(&run_fixture.step);
    }
    const call_budget = b.addExecutable(.{
        .name = "c-api-call-budget",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/c_api_call_budget.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .sanitize_thread = tsan,
            .imports = &.{
                .{ .name = "regex", .module = regex_mod },
                .{ .name = "gc", .module = gc_mod },
            },
        }),
    });
    call_budget.root_module.addOptions("engine_options", engine_options);
    call_budget.root_module.linkLibrary(lib);
    const run_call_budget = b.addRunArtifact(call_budget);
    const call_budget_step = b.step("test-c-api-call-budget", "Verify nested C function calls retain the host execution budget");
    call_budget_step.dependOn(&run_call_budget.step);
    const install_call_budget = b.addInstallArtifact(call_budget, .{});
    call_budget_step.dependOn(&install_call_budget.step);
    c_api_test_step.dependOn(&run_call_budget.step);

    const reentrant_lifecycle = b.addExecutable(.{
        .name = "reentrant-script-lifecycle",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/reentrant_script_lifecycle.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .sanitize_thread = tsan,
            .imports = &.{
                .{ .name = "regex", .module = regex_mod },
                .{ .name = "gc", .module = gc_mod },
            },
        }),
    });
    reentrant_lifecycle.root_module.addOptions("engine_options", engine_options);
    const run_reentrant_lifecycle = b.addRunArtifact(reentrant_lifecycle);
    const reentrant_lifecycle_step = b.step("test-script-reentrant-lifecycle", "Verify native GIL/no-GIL Script keepalive ownership");
    reentrant_lifecycle_step.dependOn(&run_reentrant_lifecycle.step);
    const install_reentrant_lifecycle = b.addInstallArtifact(reentrant_lifecycle, .{});
    reentrant_lifecycle_step.dependOn(&install_reentrant_lifecycle.step);
    c_api_test_step.dependOn(&run_reentrant_lifecycle.step);

    const home_public_abi_fixture = b.addExecutable(.{
        .name = "home-public-abi-7ed99c02",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/abi/home_public_c_7ed99c02.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .sanitize_thread = tsan,
        }),
    });
    home_public_abi_fixture.root_module.linkLibrary(lib);
    const run_home_public_abi_fixture = b.addRunArtifact(home_public_abi_fixture);
    run_home_public_abi_fixture.step.dependOn(&home_public_abi_audit_cmd.step);
    const home_public_abi_test_step = b.step(
        "test-home-public-abi",
        "Compile, link, and run the pinned Home Zig C-ABI consumer",
    );
    home_public_abi_test_step.dependOn(&run_home_public_abi_fixture.step);

    const private_encoded_value_fixture = b.addExecutable(.{
        .name = "private-encoded-value-smoke",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/abi/private_encoded_value_smoke.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "js", .module = mod }},
        }),
    });
    const run_private_encoded_value_fixture = b.addRunArtifact(private_encoded_value_fixture);
    const private_encoded_value_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/private_abi/encoded_value.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const run_private_encoded_value_tests = b.addRunArtifact(private_encoded_value_tests);
    const private_encoded_value_step = b.step(
        "test-private-abi-value",
        "Verify the pinned JSC64 EncodedJSValue boundary codec",
    );
    private_encoded_value_step.dependOn(&run_private_encoded_value_fixture.step);
    private_encoded_value_step.dependOn(&run_private_encoded_value_tests.step);

    const home_private_value_fixture = b.addExecutable(.{
        .name = "home-private-value-shims",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/abi/home_private_value_shims.zig"),
            .target = target,
            .optimize = optimize,
            .sanitize_thread = tsan,
        }),
    });
    home_private_value_fixture.root_module.linkLibrary(home_private_lib);
    const run_home_private_value_fixture = b.addRunArtifact(home_private_value_fixture);
    run_home_private_value_fixture.step.dependOn(&home_private_abi_audit_cmd.step);
    const home_private_abi_test_step = b.step(
        "test-home-private-abi",
        "Compile, link, and run implemented Home private-ABI slices",
    );
    home_private_abi_test_step.dependOn(&run_home_private_value_fixture.step);

    const home_private_consumer_providers_fixture = b.addExecutable(.{
        .name = "home-private-consumer-providers",
        .root_module = b.createModule(.{
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .link_libcpp = true,
            .sanitize_thread = tsan,
        }),
    });
    home_private_consumer_providers_fixture.root_module.addCSourceFile(.{
        .file = b.path("tests/abi/private_consumer_providers.cpp"),
    });
    home_private_consumer_providers_fixture.root_module.addIncludePath(b.path("include"));
    home_private_consumer_providers_fixture.root_module.linkLibrary(home_private_lib);
    const run_home_private_consumer_providers_fixture = b.addRunArtifact(home_private_consumer_providers_fixture);
    run_home_private_consumer_providers_fixture.step.dependOn(&home_private_abi_audit_cmd.step);

    const bun_private_consumer_providers_fixture = b.addExecutable(.{
        .name = "bun-private-consumer-providers",
        .root_module = b.createModule(.{
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .link_libcpp = true,
            .sanitize_thread = tsan,
        }),
    });
    bun_private_consumer_providers_fixture.root_module.addCSourceFile(.{
        .file = b.path("tests/abi/private_consumer_providers.cpp"),
    });
    bun_private_consumer_providers_fixture.root_module.addIncludePath(b.path("include"));
    bun_private_consumer_providers_fixture.root_module.linkLibrary(bun_private_lib);
    const run_bun_private_consumer_providers_fixture = b.addRunArtifact(bun_private_consumer_providers_fixture);
    run_bun_private_consumer_providers_fixture.step.dependOn(&bun_private_abi_audit_cmd.step);

    const private_consumer_providers_test_step = b.step(
        "test-private-consumer-providers",
        "Compile, final-link, and run both pinned consumer-provider witnesses",
    );
    private_consumer_providers_test_step.dependOn(&run_home_private_consumer_providers_fixture.step);
    private_consumer_providers_test_step.dependOn(&run_bun_private_consumer_providers_fixture.step);

    const bun_private_sql_structure_fixture = b.addExecutable(.{
        .name = "bun-private-sql-structure",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/abi/bun_private_sql_structure.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .sanitize_thread = tsan,
        }),
    });
    bun_private_sql_structure_fixture.root_module.linkLibrary(bun_private_lib);
    const run_bun_private_sql_structure_fixture = b.addRunArtifact(bun_private_sql_structure_fixture);
    run_bun_private_sql_structure_fixture.step.dependOn(&bun_private_abi_audit_cmd.step);
    const bun_private_sql_structure_test_step = b.step(
        "test-bun-private-sql-structure",
        "Compile, link, and run Bun's private SQL Structure boundary",
    );
    bun_private_sql_structure_test_step.dependOn(&run_bun_private_sql_structure_fixture.step);

    const home_private_global_lifecycle_fixture = b.addExecutable(.{
        .name = "home-private-global-lifecycle",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/abi/home_private_global_lifecycle.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .sanitize_thread = tsan,
        }),
    });
    home_private_global_lifecycle_fixture.root_module.linkLibrary(home_private_lib);
    const run_home_private_global_lifecycle_fixture = b.addRunArtifact(home_private_global_lifecycle_fixture);
    run_home_private_global_lifecycle_fixture.step.dependOn(&home_private_abi_audit_cmd.step);

    const bun_private_global_lifecycle_fixture = b.addExecutable(.{
        .name = "bun-private-global-lifecycle",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/abi/bun_private_global_lifecycle.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .sanitize_thread = tsan,
        }),
    });
    bun_private_global_lifecycle_fixture.root_module.linkLibrary(bun_private_lib);
    const run_bun_private_global_lifecycle_fixture = b.addRunArtifact(bun_private_global_lifecycle_fixture);
    run_bun_private_global_lifecycle_fixture.step.dependOn(&bun_private_abi_audit_cmd.step);
    const private_global_lifecycle_test_step = b.step(
        "test-private-global-lifecycle",
        "Compile, link, and run both pinned global-object lifecycle boundaries",
    );
    private_global_lifecycle_test_step.dependOn(&run_home_private_global_lifecycle_fixture.step);
    private_global_lifecycle_test_step.dependOn(&run_bun_private_global_lifecycle_fixture.step);

    const home_private_process_initialization_fixture = b.addExecutable(.{
        .name = "home-private-process-initialization",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/abi/home_private_process_initialization.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .sanitize_thread = tsan,
        }),
    });
    home_private_process_initialization_fixture.root_module.linkLibrary(home_private_lib);
    const run_home_private_process_initialization_fixture = b.addRunArtifact(home_private_process_initialization_fixture);
    run_home_private_process_initialization_fixture.step.dependOn(&home_private_abi_audit_cmd.step);

    const bun_private_process_initialization_fixture = b.addExecutable(.{
        .name = "bun-private-process-initialization",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/abi/bun_private_process_initialization.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .sanitize_thread = tsan,
        }),
    });
    bun_private_process_initialization_fixture.root_module.linkLibrary(bun_private_lib);
    const run_bun_private_process_initialization_fixture = b.addRunArtifact(bun_private_process_initialization_fixture);
    run_bun_private_process_initialization_fixture.step.dependOn(&bun_private_abi_audit_cmd.step);
    const private_process_initialization_test_step = b.step(
        "test-private-process-initialization",
        "Compile, link, and run both pinned process initialization boundaries",
    );
    private_process_initialization_test_step.dependOn(&run_home_private_process_initialization_fixture.step);
    private_process_initialization_test_step.dependOn(&run_bun_private_process_initialization_fixture.step);

    const bun_private_abort_signal_fixture = b.addExecutable(.{
        .name = "bun-private-abort-signal",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/abi/bun_private_abort_signal.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .sanitize_thread = tsan,
        }),
    });
    bun_private_abort_signal_fixture.root_module.linkLibrary(bun_private_lib);
    const run_bun_private_abort_signal_fixture = b.addRunArtifact(bun_private_abort_signal_fixture);
    run_bun_private_abort_signal_fixture.step.dependOn(&bun_private_abi_audit_cmd.step);
    const bun_private_abort_signal_test_step = b.step(
        "test-bun-private-abort-signal",
        "Compile, link, and run Bun's private AbortSignal timeout boundary",
    );
    bun_private_abort_signal_test_step.dependOn(&run_bun_private_abort_signal_fixture.step);

    const bun_private_cached_bytecode_fixture = b.addExecutable(.{
        .name = "bun-private-cached-bytecode",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/abi/bun_private_cached_bytecode.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .sanitize_thread = tsan,
        }),
    });
    bun_private_cached_bytecode_fixture.root_module.linkLibrary(bun_private_lib);
    const run_bun_private_cached_bytecode_fixture = b.addRunArtifact(bun_private_cached_bytecode_fixture);
    run_bun_private_cached_bytecode_fixture.step.dependOn(&bun_private_abi_audit_cmd.step);
    const bun_private_cached_bytecode_test_step = b.step(
        "test-bun-private-cached-bytecode",
        "Compile, link, and run Bun's private cached-bytecode boundary",
    );
    bun_private_cached_bytecode_test_step.dependOn(&run_bun_private_cached_bytecode_fixture.step);

    const bun_private_vm_lifecycle_fixture = b.addExecutable(.{
        .name = "bun-private-vm-lifecycle",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/abi/bun_private_vm_lifecycle.zig"),
            .target = target,
            .optimize = optimize,
            .sanitize_thread = tsan,
        }),
    });
    bun_private_vm_lifecycle_fixture.root_module.linkLibrary(bun_private_lib);
    const run_bun_private_vm_lifecycle_fixture = b.addRunArtifact(bun_private_vm_lifecycle_fixture);
    run_bun_private_vm_lifecycle_fixture.step.dependOn(&bun_private_abi_audit_cmd.step);
    const bun_private_vm_lifecycle_test_step = b.step(
        "test-bun-private-vm-lifecycle",
        "Compile, link, and run Bun's private VM lifecycle boundary",
    );
    bun_private_vm_lifecycle_test_step.dependOn(&run_bun_private_vm_lifecycle_fixture.step);

    const home_private_hot_reload_fixture = b.addExecutable(.{
        .name = "home-private-hot-reload",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/abi/private_hot_reload.zig"),
            .target = target,
            .optimize = optimize,
            .sanitize_thread = tsan,
        }),
    });
    home_private_hot_reload_fixture.root_module.linkLibrary(home_private_lib);
    const run_home_private_hot_reload_fixture = b.addRunArtifact(home_private_hot_reload_fixture);
    run_home_private_hot_reload_fixture.step.dependOn(&home_private_abi_audit_cmd.step);

    const bun_private_hot_reload_fixture = b.addExecutable(.{
        .name = "bun-private-hot-reload",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/abi/private_hot_reload.zig"),
            .target = target,
            .optimize = optimize,
            .sanitize_thread = tsan,
        }),
    });
    bun_private_hot_reload_fixture.root_module.linkLibrary(bun_private_lib);
    const run_bun_private_hot_reload_fixture = b.addRunArtifact(bun_private_hot_reload_fixture);
    run_bun_private_hot_reload_fixture.step.dependOn(&bun_private_abi_audit_cmd.step);
    const private_hot_reload_test_step = b.step(
        "test-private-hot-reload",
        "Compile, link, and run both pinned hot-reload inspector boundaries",
    );
    private_hot_reload_test_step.dependOn(&run_home_private_hot_reload_fixture.step);
    private_hot_reload_test_step.dependOn(&run_bun_private_hot_reload_fixture.step);

    const home_private_process_signal_fixture = b.addExecutable(.{
        .name = "home-private-process-signal",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/abi/private_process_signal.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .sanitize_thread = tsan,
        }),
    });
    home_private_process_signal_fixture.root_module.linkLibrary(home_private_lib);
    const run_home_private_process_signal_fixture = b.addRunArtifact(home_private_process_signal_fixture);
    run_home_private_process_signal_fixture.step.dependOn(&home_private_abi_audit_cmd.step);

    const bun_private_process_signal_fixture = b.addExecutable(.{
        .name = "bun-private-process-signal",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/abi/private_process_signal.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .sanitize_thread = tsan,
        }),
    });
    bun_private_process_signal_fixture.root_module.linkLibrary(bun_private_lib);
    const run_bun_private_process_signal_fixture = b.addRunArtifact(bun_private_process_signal_fixture);
    run_bun_private_process_signal_fixture.step.dependOn(&bun_private_abi_audit_cmd.step);
    const private_process_signal_test_step = b.step(
        "test-private-process-signal",
        "Compile, link, and run both pinned process-signal boundaries",
    );
    private_process_signal_test_step.dependOn(&run_home_private_process_signal_fixture.step);
    private_process_signal_test_step.dependOn(&run_bun_private_process_signal_fixture.step);

    const home_private_script_execution_context_fixture = b.addExecutable(.{
        .name = "home-private-script-execution-context",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/abi/home_private_script_execution_context.zig"),
            .target = target,
            .optimize = optimize,
            .sanitize_thread = tsan,
        }),
    });
    home_private_script_execution_context_fixture.root_module.linkLibrary(home_private_lib);
    const run_home_private_script_execution_context_fixture = b.addRunArtifact(home_private_script_execution_context_fixture);
    run_home_private_script_execution_context_fixture.step.dependOn(&home_private_abi_audit_cmd.step);
    const home_private_script_execution_context_test_step = b.step(
        "test-home-private-script-execution-context",
        "Compile, link, and run Home's ScriptExecutionContext registry boundary",
    );
    home_private_script_execution_context_test_step.dependOn(&run_home_private_script_execution_context_fixture.step);

    const home_private_module_registry_shims_fixture = b.addExecutable(.{
        .name = "home-private-module-registry-shims",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/abi/private_module_registry_shims.zig"),
            .target = target,
            .optimize = optimize,
            .sanitize_thread = tsan,
        }),
    });
    home_private_module_registry_shims_fixture.root_module.linkLibrary(home_private_lib);
    const run_home_private_module_registry_shims_fixture = b.addRunArtifact(home_private_module_registry_shims_fixture);
    run_home_private_module_registry_shims_fixture.step.dependOn(&home_private_abi_audit_cmd.step);

    const bun_private_module_registry_shims_fixture = b.addExecutable(.{
        .name = "bun-private-module-registry-shims",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/abi/private_module_registry_shims.zig"),
            .target = target,
            .optimize = optimize,
            .sanitize_thread = tsan,
        }),
    });
    bun_private_module_registry_shims_fixture.root_module.linkLibrary(bun_private_lib);
    const run_bun_private_module_registry_shims_fixture = b.addRunArtifact(bun_private_module_registry_shims_fixture);
    run_bun_private_module_registry_shims_fixture.step.dependOn(&bun_private_abi_audit_cmd.step);
    const private_module_registry_shims_test_step = b.step(
        "test-private-module-registry-shims",
        "Compile, link, and run both retired module-registry snapshot shims",
    );
    private_module_registry_shims_test_step.dependOn(&run_home_private_module_registry_shims_fixture.step);
    private_module_registry_shims_test_step.dependOn(&run_bun_private_module_registry_shims_fixture.step);

    const home_private_heap_snapshot_fixture = b.addExecutable(.{
        .name = "home-private-heap-snapshot",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/abi/home_private_heap_snapshot.zig"),
            .target = target,
            .optimize = optimize,
            .sanitize_thread = tsan,
            .link_libc = true,
        }),
    });
    home_private_heap_snapshot_fixture.root_module.linkLibrary(home_private_lib);
    const run_home_private_heap_snapshot_fixture = b.addRunArtifact(home_private_heap_snapshot_fixture);
    run_home_private_heap_snapshot_fixture.step.dependOn(&home_private_abi_audit_cmd.step);

    const bun_private_heap_snapshot_fixture = b.addExecutable(.{
        .name = "bun-private-heap-snapshot",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/abi/bun_private_heap_snapshot.zig"),
            .target = target,
            .optimize = optimize,
            .sanitize_thread = tsan,
            .link_libc = true,
        }),
    });
    bun_private_heap_snapshot_fixture.root_module.linkLibrary(bun_private_lib);
    const run_bun_private_heap_snapshot_fixture = b.addRunArtifact(bun_private_heap_snapshot_fixture);
    run_bun_private_heap_snapshot_fixture.step.dependOn(&bun_private_abi_audit_cmd.step);
    const private_heap_snapshot_test_step = b.step(
        "test-private-heap-snapshot",
        "Compile, link, and run both pinned heap-snapshot ownership profiles",
    );
    private_heap_snapshot_test_step.dependOn(&run_home_private_heap_snapshot_fixture.step);
    private_heap_snapshot_test_step.dependOn(&run_bun_private_heap_snapshot_fixture.step);

    const home_private_cpu_profile_fixture = b.addExecutable(.{
        .name = "home-private-cpu-profile",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/abi/home_private_cpu_profile.zig"),
            .target = target,
            .optimize = optimize,
            .sanitize_thread = tsan,
            .link_libc = true,
        }),
    });
    home_private_cpu_profile_fixture.root_module.linkLibrary(home_private_lib);
    const run_home_private_cpu_profile_fixture = b.addRunArtifact(home_private_cpu_profile_fixture);
    run_home_private_cpu_profile_fixture.step.dependOn(&home_private_abi_audit_cmd.step);

    const bun_private_cpu_profile_fixture = b.addExecutable(.{
        .name = "bun-private-cpu-profile",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/abi/bun_private_cpu_profile.zig"),
            .target = target,
            .optimize = optimize,
            .sanitize_thread = tsan,
            .link_libc = true,
        }),
    });
    bun_private_cpu_profile_fixture.root_module.linkLibrary(bun_private_lib);
    const run_bun_private_cpu_profile_fixture = b.addRunArtifact(bun_private_cpu_profile_fixture);
    run_bun_private_cpu_profile_fixture.step.dependOn(&bun_private_abi_audit_cmd.step);
    const private_cpu_profile_test_step = b.step(
        "test-private-cpu-profile",
        "Compile, link, and run both pinned CPU-profiler ownership profiles",
    );
    private_cpu_profile_test_step.dependOn(&run_home_private_cpu_profile_fixture.step);
    private_cpu_profile_test_step.dependOn(&run_bun_private_cpu_profile_fixture.step);

    const home_private_readable_stream_fixture = b.addExecutable(.{
        .name = "home-private-readable-stream",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/abi/private_readable_stream.zig"),
            .target = target,
            .optimize = optimize,
            .sanitize_thread = tsan,
            .link_libc = true,
        }),
    });
    home_private_readable_stream_fixture.root_module.linkLibrary(home_private_lib);
    const run_home_private_readable_stream_fixture = b.addRunArtifact(home_private_readable_stream_fixture);
    run_home_private_readable_stream_fixture.step.dependOn(&home_private_abi_audit_cmd.step);

    const bun_private_readable_stream_fixture = b.addExecutable(.{
        .name = "bun-private-readable-stream",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/abi/private_readable_stream.zig"),
            .target = target,
            .optimize = optimize,
            .sanitize_thread = tsan,
            .link_libc = true,
        }),
    });
    bun_private_readable_stream_fixture.root_module.linkLibrary(bun_private_lib);
    const run_bun_private_readable_stream_fixture = b.addRunArtifact(bun_private_readable_stream_fixture);
    run_bun_private_readable_stream_fixture.step.dependOn(&bun_private_abi_audit_cmd.step);
    const private_readable_stream_test_step = b.step(
        "test-private-readable-stream",
        "Compile, link, and run both pinned ReadableStream consumer profiles",
    );
    private_readable_stream_test_step.dependOn(&run_home_private_readable_stream_fixture.step);
    private_readable_stream_test_step.dependOn(&run_bun_private_readable_stream_fixture.step);

    const home_private_wasm_streaming_fixture = b.addExecutable(.{
        .name = "home-private-wasm-streaming-compiler",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/abi/private_wasm_streaming_compiler.zig"),
            .target = target,
            .optimize = optimize,
            .sanitize_thread = tsan,
            .link_libc = true,
        }),
    });
    home_private_wasm_streaming_fixture.root_module.linkLibrary(home_private_lib);
    const run_home_private_wasm_streaming_fixture = b.addRunArtifact(home_private_wasm_streaming_fixture);
    run_home_private_wasm_streaming_fixture.step.dependOn(&home_private_abi_audit_cmd.step);

    const bun_private_wasm_streaming_fixture = b.addExecutable(.{
        .name = "bun-private-wasm-streaming-compiler",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/abi/private_wasm_streaming_compiler.zig"),
            .target = target,
            .optimize = optimize,
            .sanitize_thread = tsan,
            .link_libc = true,
        }),
    });
    bun_private_wasm_streaming_fixture.root_module.linkLibrary(bun_private_lib);
    const run_bun_private_wasm_streaming_fixture = b.addRunArtifact(bun_private_wasm_streaming_fixture);
    run_bun_private_wasm_streaming_fixture.step.dependOn(&bun_private_abi_audit_cmd.step);
    const private_wasm_streaming_test_step = b.step(
        "test-private-wasm-streaming-compiler",
        "Compile, link, and run both pinned Wasm StreamingCompiler profiles",
    );
    private_wasm_streaming_test_step.dependOn(&run_home_private_wasm_streaming_fixture.step);
    private_wasm_streaming_test_step.dependOn(&run_bun_private_wasm_streaming_fixture.step);

    const home_private_error_code_fixture = b.addExecutable(.{
        .name = "home-private-error-code",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/abi/private_error_code.zig"),
            .target = target,
            .optimize = optimize,
            .sanitize_thread = tsan,
        }),
    });
    home_private_error_code_fixture.root_module.linkLibrary(home_private_lib);
    const run_home_private_error_code_fixture = b.addRunArtifact(home_private_error_code_fixture);
    run_home_private_error_code_fixture.step.dependOn(&home_private_abi_audit_cmd.step);

    const bun_private_error_code_fixture = b.addExecutable(.{
        .name = "bun-private-error-code",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/abi/private_error_code.zig"),
            .target = target,
            .optimize = optimize,
            .sanitize_thread = tsan,
        }),
    });
    bun_private_error_code_fixture.root_module.linkLibrary(bun_private_lib);
    const run_bun_private_error_code_fixture = b.addRunArtifact(bun_private_error_code_fixture);
    run_bun_private_error_code_fixture.step.dependOn(&bun_private_abi_audit_cmd.step);
    const private_error_code_test_step = b.step(
        "test-private-error-code",
        "Compile, link, and run both pinned ErrorCode diagnostic boundaries",
    );
    private_error_code_test_step.dependOn(&run_home_private_error_code_fixture.step);
    private_error_code_test_step.dependOn(&run_bun_private_error_code_fixture.step);

    const home_private_inspector_agents_fixture = b.addExecutable(.{
        .name = "home-private-inspector-agents",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/abi/private_inspector_agents.zig"),
            .target = target,
            .optimize = optimize,
            .sanitize_thread = tsan,
        }),
    });
    home_private_inspector_agents_fixture.root_module.linkLibrary(home_private_lib);
    const run_home_private_inspector_agents_fixture = b.addRunArtifact(home_private_inspector_agents_fixture);
    run_home_private_inspector_agents_fixture.step.dependOn(&home_private_abi_audit_cmd.step);

    const bun_private_inspector_agents_fixture = b.addExecutable(.{
        .name = "bun-private-inspector-agents",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/abi/private_inspector_agents.zig"),
            .target = target,
            .optimize = optimize,
            .sanitize_thread = tsan,
        }),
    });
    bun_private_inspector_agents_fixture.root_module.linkLibrary(bun_private_lib);
    const run_bun_private_inspector_agents_fixture = b.addRunArtifact(bun_private_inspector_agents_fixture);
    run_bun_private_inspector_agents_fixture.step.dependOn(&bun_private_abi_audit_cmd.step);
    const private_inspector_agents_test_step = b.step(
        "test-private-inspector-agents",
        "Compile, link, and run both pinned lifecycle/test inspector-agent boundaries",
    );
    private_inspector_agents_test_step.dependOn(&run_home_private_inspector_agents_fixture.step);
    private_inspector_agents_test_step.dependOn(&run_bun_private_inspector_agents_fixture.step);

    const bun_private_property_iterator_fixture = b.addExecutable(.{
        .name = "bun-private-property-iterator",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/abi/bun_private_property_iterator.zig"),
            .target = target,
            .optimize = optimize,
            .sanitize_thread = tsan,
        }),
    });
    bun_private_property_iterator_fixture.root_module.linkLibrary(bun_private_lib);
    const run_bun_private_property_iterator_fixture = b.addRunArtifact(bun_private_property_iterator_fixture);
    run_bun_private_property_iterator_fixture.step.dependOn(&bun_private_abi_audit_cmd.step);
    const bun_private_property_iterator_test_step = b.step(
        "test-bun-private-property-iterator",
        "Compile, link, and run Bun's private property-iterator boundary",
    );
    bun_private_property_iterator_test_step.dependOn(&run_bun_private_property_iterator_fixture.step);

    const bun_private_c_api_extensions_fixture = b.addExecutable(.{
        .name = "bun-private-c-api-extensions",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/abi/bun_private_c_api_extensions.zig"),
            .target = target,
            .optimize = optimize,
            .sanitize_thread = tsan,
        }),
    });
    bun_private_c_api_extensions_fixture.root_module.linkLibrary(bun_private_lib);
    const run_bun_private_c_api_extensions_fixture = b.addRunArtifact(bun_private_c_api_extensions_fixture);
    run_bun_private_c_api_extensions_fixture.step.dependOn(&bun_private_abi_audit_cmd.step);
    const bun_private_c_api_extensions_test_step = b.step(
        "test-bun-private-c-api-extensions",
        "Compile, link, and run Bun's private call/proxy/async-context extensions",
    );
    bun_private_c_api_extensions_test_step.dependOn(&run_bun_private_c_api_extensions_fixture.step);

    const bun_private_array_buffer_fixture = b.addExecutable(.{
        .name = "bun-private-array-buffer",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/abi/bun_private_array_buffer.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .sanitize_thread = tsan,
        }),
    });
    bun_private_array_buffer_fixture.root_module.linkLibrary(bun_private_lib);
    const run_bun_private_array_buffer_fixture = b.addRunArtifact(bun_private_array_buffer_fixture);
    run_bun_private_array_buffer_fixture.step.dependOn(&bun_private_abi_audit_cmd.step);
    const bun_private_array_buffer_test_step = b.step(
        "test-bun-private-array-buffer",
        "Compile, link, and run Bun's private ArrayBuffer ownership boundary",
    );
    bun_private_array_buffer_test_step.dependOn(&run_bun_private_array_buffer_fixture.step);

    const bun_private_dom_form_data_fixture = b.addExecutable(.{
        .name = "bun-private-dom-form-data",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/abi/bun_private_dom_form_data.zig"),
            .target = target,
            .optimize = optimize,
            .sanitize_thread = tsan,
        }),
    });
    bun_private_dom_form_data_fixture.root_module.linkLibrary(bun_private_lib);
    const run_bun_private_dom_form_data_fixture = b.addRunArtifact(bun_private_dom_form_data_fixture);
    run_bun_private_dom_form_data_fixture.step.dependOn(&bun_private_abi_audit_cmd.step);
    const bun_private_dom_form_data_test_step = b.step(
        "test-bun-private-dom-form-data",
        "Compile, link, and run Bun's private DOMFormData boundary",
    );
    bun_private_dom_form_data_test_step.dependOn(&run_bun_private_dom_form_data_fixture.step);

    const bun_private_fetch_headers_fixture = b.addExecutable(.{
        .name = "bun-private-fetch-headers",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/abi/bun_private_fetch_headers.zig"),
            .target = target,
            .optimize = optimize,
            .sanitize_thread = tsan,
        }),
    });
    bun_private_fetch_headers_fixture.root_module.linkLibrary(bun_private_lib);
    const run_bun_private_fetch_headers_fixture = b.addRunArtifact(bun_private_fetch_headers_fixture);
    run_bun_private_fetch_headers_fixture.step.dependOn(&bun_private_abi_audit_cmd.step);
    const bun_private_fetch_headers_bridge_absent_fixture = b.addExecutable(.{
        .name = "bun-private-fetch-headers-bridge-absent",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/abi/bun_private_fetch_headers_bridge_absent.zig"),
            .target = target,
            .optimize = optimize,
            .sanitize_thread = tsan,
        }),
    });
    bun_private_fetch_headers_bridge_absent_fixture.root_module.linkLibrary(bun_private_lib);
    const run_bun_private_fetch_headers_bridge_absent_fixture = b.addRunArtifact(bun_private_fetch_headers_bridge_absent_fixture);
    run_bun_private_fetch_headers_bridge_absent_fixture.step.dependOn(&bun_private_abi_audit_cmd.step);
    const bun_private_fetch_headers_test_step = b.step(
        "test-bun-private-fetch-headers",
        "Compile, link, and run Bun's private FetchHeaders boundary",
    );
    bun_private_fetch_headers_test_step.dependOn(&run_bun_private_fetch_headers_fixture.step);
    bun_private_fetch_headers_test_step.dependOn(&run_bun_private_fetch_headers_bridge_absent_fixture.step);

    const repeat_home_private_value_fixture = b.addRunArtifact(home_private_value_fixture);
    repeat_home_private_value_fixture.step.dependOn(&home_private_abi_audit_cmd.step);
    const repeat_bun_private_fetch_headers_fixture = b.addRunArtifact(bun_private_fetch_headers_fixture);
    repeat_bun_private_fetch_headers_fixture.step.dependOn(&bun_private_abi_audit_cmd.step);
    const mixed_private_abi_test_step = b.step(
        "test-private-abi-mixed-profiles",
        "Run repeated Home and Bun private fixtures together with isolated tag profiles",
    );
    mixed_private_abi_test_step.dependOn(&run_home_private_value_fixture.step);
    mixed_private_abi_test_step.dependOn(&repeat_home_private_value_fixture.step);
    mixed_private_abi_test_step.dependOn(&run_bun_private_fetch_headers_fixture.step);
    mixed_private_abi_test_step.dependOn(&repeat_bun_private_fetch_headers_fixture.step);

    const private_jstype_fixture = b.addExecutable(.{
        .name = "private-jstype-shims",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/abi/private_jstype_shims.zig"),
            .target = target,
            .optimize = optimize,
            .sanitize_thread = tsan,
        }),
    });
    private_jstype_fixture.root_module.addOptions("private_abi_options", private_abi_options);
    private_jstype_fixture.root_module.linkLibrary(lib);
    const run_private_jstype_fixture = b.addRunArtifact(private_jstype_fixture);
    run_private_jstype_fixture.step.dependOn(&private_jstype_abi_audit_cmd.step);
    run_private_jstype_fixture.step.dependOn(if (private_abi_is_bun)
        &bun_private_abi_audit_cmd.step
    else
        &home_private_abi_audit_cmd.step);
    const private_jstype_test_step = b.step(
        "test-private-jstype",
        "Compile, link, and run the selected private JSType profile",
    );
    private_jstype_test_step.dependOn(&run_private_jstype_fixture.step);

    const c_api_value_diff = b.addExecutable(.{
        .name = "c-api-value-diff-zig-js",
        .root_module = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true, .sanitize_thread = tsan }),
    });
    c_api_value_diff.root_module.addCSourceFile(.{ .file = b.path("tests/c_api_value_diff.c") });
    c_api_value_diff.root_module.addIncludePath(b.path("include"));
    c_api_value_diff.root_module.linkLibrary(lib);
    const c_api_context_group_diff = b.addExecutable(.{
        .name = "c-api-context-group-diff-zig-js",
        .root_module = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true, .sanitize_thread = tsan }),
    });
    c_api_context_group_diff.root_module.addCSourceFile(.{ .file = b.path("tests/c_api_context_group_diff.c") });
    c_api_context_group_diff.root_module.addIncludePath(b.path("include"));
    c_api_context_group_diff.root_module.linkLibrary(lib);
    const c_api_jsc_diff_cmd = b.addSystemCommand(&.{ "/usr/bin/env", home_tool, "run", "tools/c-api-jsc-diff.ts" });
    c_api_jsc_diff_cmd.addArtifactArg(c_api_value_diff);
    c_api_jsc_diff_cmd.addArtifactArg(c_api_context_group_diff);
    c_api_jsc_diff_cmd.addArtifactArg(c_api_inherited_host_get);
    const c_api_jsc_diff_step = b.step("c-api-jsc-diff", "Compare the completed value C API against pinned system JSC");
    c_api_jsc_diff_step.dependOn(&c_api_jsc_diff_cmd.step);

    const wasm_exception_jsc_diff = b.addExecutable(.{
        .name = "wasm-exception-jsc-diff-zig-js",
        .root_module = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true, .sanitize_thread = tsan }),
    });
    wasm_exception_jsc_diff.root_module.addCSourceFile(.{ .file = b.path("tests/wasm_exception_jsc_diff.c") });
    wasm_exception_jsc_diff.root_module.addIncludePath(b.path("include"));
    wasm_exception_jsc_diff.root_module.linkLibrary(lib);
    const wasm_exception_jsc_diff_cmd = b.addSystemCommand(&.{ "/usr/bin/env", home_tool, "run", "tools/wasm-exception-jsc-diff.ts" });
    wasm_exception_jsc_diff_cmd.addArtifactArg(wasm_exception_jsc_diff);
    const wasm_exception_jsc_diff_step = b.step(
        "wasm-exception-jsc-diff",
        "Compare the WebAssembly exception JavaScript API with system JSC",
    );
    wasm_exception_jsc_diff_step.dependOn(&wasm_exception_jsc_diff_cmd.step);

    // Unit tests over the root module (engine core + C-API).
    // `-Dtsan` builds them under ThreadSanitizer — the concurrency gate for
    // the agent/worker/waiter machinery (issue #1).
    const test_filter = b.option([]const u8, "test-filter", "Only run unit tests whose name contains this substring");
    const unit_shard_index = b.option(usize, "unit-shard-index", "Run only this zero-based unit-test shard index") orelse null;
    const unit_shard_count = b.option(usize, "unit-shard-count", "Split unit tests across this many shards") orelse null;
    const tests = b.addTest(.{
        .test_runner = .{
            .path = b.path("tools/unit_test_runner.zig"),
            .mode = .simple,
        },
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/root.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .sanitize_thread = tsan,
            .imports = &.{
                .{ .name = "regex", .module = regex_mod },
                .{ .name = "gc", .module = gc_mod },
            },
        }),
    });
    tests.root_module.addOptions("private_abi_options", private_abi_options);
    tests.root_module.addOptions("engine_options", engine_options);
    const run_tests = b.addRunArtifact(tests);
    run_tests.setEnvironmentVariable("TZ", "UTC");
    if (test_filter) |filter| {
        run_tests.setEnvironmentVariable("UNIT_TEST_FILTER", filter);
    }
    if (unit_shard_count) |count| {
        run_tests.setEnvironmentVariable("UNIT_SHARD_INDEX", b.fmt("{d}", .{unit_shard_index orelse 0}));
        run_tests.setEnvironmentVariable("UNIT_SHARD_COUNT", b.fmt("{d}", .{count}));
    }

    const test_step = b.step("test", "Run zig-js unit tests");
    test_step.dependOn(&run_tests.step);
    if (test_filter == null and unit_shard_count == null) {
        test_step.dependOn(&run_hosted_values.step);
    }

    // `zig build test` runs the whole suite in one single-threaded process,
    // which on this suite is hours on one core while every other core idles.
    // The driver discovers the exact linked test list and assigns it using
    // timing history from the prior run. Shards share the one built binary, so
    // changing `-Dunit-jobs` costs no relink. The serial step stays as-is for
    // CI legs that already shard themselves.
    const parallel_driver_test = b.addSystemCommand(&.{ "/usr/bin/env", home_tool, "run", "tools/unit-test-parallel.ts", "--self-test" });
    const parallel_tests = b.addSystemCommand(&.{ "/usr/bin/env", home_tool, "run", "tools/unit-test-parallel.ts" });
    parallel_tests.addFileArg(tests.getEmittedBin());
    parallel_tests.setEnvironmentVariable("TZ", "UTC");
    if (test_filter) |filter| {
        parallel_tests.setEnvironmentVariable("UNIT_TEST_FILTER", filter);
    }
    if (b.option(usize, "unit-jobs", "Parallel shard count for `zig build test-parallel`")) |jobs| {
        parallel_tests.addArgs(&.{ "--jobs", b.fmt("{d}", .{jobs}) });
    }
    if (b.option([]const u8, "unit-log-dir", "Per-shard log/history directory for `zig build test-parallel`")) |log_dir| {
        parallel_tests.addArgs(&.{ "--log-dir", log_dir });
    }
    parallel_tests.has_side_effects = true;
    const parallel_test_step = b.step("test-parallel", "Run zig-js unit tests as parallel shards");
    parallel_test_step.dependOn(&parallel_driver_test.step);
    parallel_test_step.dependOn(&parallel_tests.step);
    if (test_filter == null) {
        parallel_test_step.dependOn(&run_hosted_values.step);
    }

    const iteration_parser = b.createModule(.{
        .root_source_file = b.path("src/parser.zig"),
        .target = target,
        .optimize = optimize,
        .sanitize_thread = tsan,
        .imports = &.{
            .{ .name = "regex", .module = regex_mod },
            .{ .name = "gc", .module = gc_mod },
        },
    });
    const iteration_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/parser_iteration_heads.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .sanitize_thread = tsan,
            .imports = &.{.{ .name = "parser", .module = iteration_parser }},
        }),
    });
    const run_iteration_tests = b.addRunArtifact(iteration_tests);
    const iteration_step = b.step("test-parser-iteration-heads", "Parse compact iteration heads with later regexp bodies");
    iteration_step.dependOn(&run_iteration_tests.step);
    if (test_filter == null) {
        parallel_test_step.dependOn(&run_iteration_tests.step);
        if (unit_shard_count == null) {
            test_step.dependOn(&run_iteration_tests.step);
        }
    }

    const arrow_lookahead_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/parser_arrow_lookahead.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .sanitize_thread = tsan,
            .imports = &.{.{ .name = "parser", .module = iteration_parser }},
        }),
    });
    const run_arrow_lookahead_tests = b.addRunArtifact(arrow_lookahead_tests);
    const arrow_lookahead_step = b.step("test-parser-arrow-lookahead", "Tell arrows from groups without rescanning minified bundles");
    arrow_lookahead_step.dependOn(&run_arrow_lookahead_tests.step);
    if (test_filter == null) {
        parallel_test_step.dependOn(&run_arrow_lookahead_tests.step);
        if (unit_shard_count == null) {
            test_step.dependOn(&run_arrow_lookahead_tests.step);
        }
    }

    // Small production JIT test root for tight development loops. It uses the
    // same runtime filter as the full root, so distinct filters reuse its linked
    // artifact too. The target, optimization, sanitizer, dependencies, and test
    // runner stay aligned; the full step remains the integration gate.
    const focused_jit_tests = b.addTest(.{
        .test_runner = .{
            .path = b.path("tools/unit_test_runner.zig"),
            .mode = .simple,
        },
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/focused_jit_tests.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .sanitize_thread = tsan,
            .imports = &.{
                .{ .name = "regex", .module = regex_mod },
                .{ .name = "gc", .module = gc_mod },
            },
        }),
    });
    focused_jit_tests.root_module.addOptions("private_abi_options", private_abi_options);
    focused_jit_tests.root_module.addOptions("engine_options", engine_options);
    const run_focused_jit_tests = b.addRunArtifact(focused_jit_tests);
    // Imported production modules bring their transitive test declarations
    // into the linked artifact. Execute only JIT-owned namespaces by default;
    // an explicit filter remains authoritative for narrower probes.
    run_focused_jit_tests.setEnvironmentVariable("UNIT_TEST_FILTER", test_filter orelse "jit");
    const focused_jit_step = b.step("test-jit", "Run focused production baseline-JIT tests");
    focused_jit_step.dependOn(&run_focused_jit_tests.step);

    // Conformance runner: `zig build conformance` reports the pass percentage
    // over the curated (test262-style) suite.
    const conformance = b.addExecutable(.{
        .name = "conformance",
        .root_module = b.createModule(.{
            .root_source_file = b.path("conformance/runner.zig"),
            .target = target,
            .optimize = optimize,
            .sanitize_thread = tsan,
            .imports = &.{.{ .name = "js", .module = mod }},
        }),
    });
    const run_conformance = b.addRunArtifact(conformance);
    const conformance_step = b.step("conformance", "Run the JS conformance suite");
    conformance_step.dependOn(&run_conformance.step);

    // Upstream WebAssembly wg-1.0 corpus evaluator. `tools/wasm-spec.ts`
    // converts each pinned WAST file with the revision-matched WABT tool and
    // invokes this executable in an isolated Context. Keeping conversion in the
    // orchestrator makes every command and non-applicable text-format assertion
    // visible in the checked-in machine-readable inventory.
    const wasm_spec_eval = b.addExecutable(.{
        .name = "wasm-spec-eval",
        .root_module = b.createModule(.{
            .root_source_file = b.path("conformance/wasm_spec_eval.zig"),
            .target = target,
            .optimize = optimize,
            .sanitize_thread = tsan,
            .imports = &.{.{ .name = "js", .module = mod }},
        }),
    });
    const wasm_spec_eval_install = b.addInstallArtifact(wasm_spec_eval, .{});
    const wasm_spec_eval_step = b.step("wasm-spec-eval", "Build the upstream WebAssembly corpus evaluator");
    wasm_spec_eval_step.dependOn(&wasm_spec_eval_install.step);
    // Native WebAssembly wg-1.0 spec runner: `zig build wasm-spec` executes
    // the packed upstream suite (tests/wasm/spec/{manifest.json,modules.bin})
    // through the engine's real JS WebAssembly API and prints the
    // machine-readable pass/fail/skip inventory. The runner re-executes itself
    // once per .wast file (WASM_SPEC_WORKER=<file>) for crash isolation.
    // `-Dwasm-spec-filter=<substr>` runs only matching files;
    // `-Dwasm-spec-out=<path>` also writes the aggregate inventory JSON.
    // Compatibility: the CI smoke gate invokes this step with
    // `-Dwast2json=<path>` (accepted, unused — the packed artifacts already
    // embed converter output, so no converter is needed at run time) and
    // `-Dwasm-spec-inventory=<path>` (alias of `-Dwasm-spec-out`).
    const wasm_spec_filter = b.option([]const u8, "wasm-spec-filter", "wasm-spec: run only files whose name contains this substring") orelse "";
    const wasm_spec_out_compat = b.option([]const u8, "wasm-spec-inventory", "wasm-spec: alias of -Dwasm-spec-out (CI smoke gate compatibility)") orelse "";
    _ = b.option([]const u8, "wast2json", "wasm-spec: accepted for CI compatibility; the packed runner needs no converter at run time") orelse "";
    const wasm_spec_out = b.option([]const u8, "wasm-spec-out", "wasm-spec: also write the aggregate inventory JSON to this path") orelse wasm_spec_out_compat;
    const wasm_spec_options = b.addOptions();
    wasm_spec_options.addOption([]const u8, "filter", wasm_spec_filter);
    wasm_spec_options.addOption([]const u8, "out", wasm_spec_out);
    const wasm_spec = b.addExecutable(.{
        .name = "wasm-spec",
        .root_module = b.createModule(.{
            .root_source_file = b.path("conformance/wasm_spec.zig"),
            .target = target,
            .optimize = optimize,
            .sanitize_thread = tsan,
            .imports = &.{.{ .name = "js", .module = mod }},
        }),
    });
    wasm_spec.root_module.addOptions("build_options", wasm_spec_options);
    const run_wasm_spec = b.addRunArtifact(wasm_spec);
    const wasm_spec_step = b.step("wasm-spec", "Run the pinned WebAssembly wg-1.0 spec suite and emit the pass/fail/skip inventory");
    wasm_spec_step.dependOn(&run_wasm_spec.step);
    const wasm_spec_install = b.addInstallArtifact(wasm_spec, .{});
    const wasm_spec_bin_step = b.step("wasm-spec-bin", "Build the wasm-spec runner exe only (no run)");
    wasm_spec_bin_step.dependOn(&wasm_spec_install.step);

    const wasm_core_3_cmd = b.addSystemCommand(&.{
        "/usr/bin/env",
        home_tool,
        "run",
        "tools/wasm-spec.ts",
        "--profile",
        "core-3",
        "--converter",
        b.option([]const u8, "wasm-core-3-converter", "Path to pinned wasm-tools 1.253.0") orelse "wasm-tools",
    });
    if (b.option([]const u8, "wasm-core-3-filter", "Run only Core 3 corpus paths containing this substring")) |filter| {
        wasm_core_3_cmd.addArgs(&.{ "--filter", filter });
    }
    if (b.option([]const u8, "wasm-core-3-inventory", "Core 3 inventory output path")) |inventory| {
        wasm_core_3_cmd.addArgs(&.{ "--inventory", inventory });
    }
    wasm_core_3_cmd.step.dependOn(&wasm_spec_eval_install.step);
    const wasm_core_3_step = b.step(
        "wasm-core-3",
        "Run the exact pinned WebAssembly Core 3 corpus and emit its inventory",
    );
    wasm_core_3_step.dependOn(&wasm_core_3_cmd.step);

    const wasm_core_main_shadow_cmd = b.addSystemCommand(&.{
        "/usr/bin/env",
        home_tool,
        "run",
        "tools/wasm-spec.ts",
        "--profile",
        "core-main-shadow",
        "--spec-root",
        b.option([]const u8, "wasm-core-main-shadow-root", "Path to the exact pinned upstream-main WebAssembly spec checkout") orelse "wasm-spec-main",
        "--converter",
        b.option([]const u8, "wasm-core-main-shadow-converter", "Path to pinned wasm-tools 1.253.0") orelse "wasm-tools",
    });
    if (b.option(bool, "wasm-core-main-shadow-changed-only", "Run only Core files changed from the stable WG3 baseline") orelse false) {
        wasm_core_main_shadow_cmd.addArg("--changed-only");
    }
    if (b.option([]const u8, "wasm-core-main-shadow-filter", "Run only upstream-main Core paths containing this substring")) |filter| {
        wasm_core_main_shadow_cmd.addArgs(&.{ "--filter", filter });
    }
    if (b.option([]const u8, "wasm-core-main-shadow-inventory", "Upstream-main shadow inventory output path")) |inventory| {
        wasm_core_main_shadow_cmd.addArgs(&.{ "--inventory", inventory });
    }
    wasm_core_main_shadow_cmd.step.dependOn(&wasm_spec_eval_install.step);
    const wasm_core_main_shadow_step = b.step(
        "wasm-core-main-shadow",
        "Run the exact-SHA WebAssembly upstream-main shadow corpus without changing stable scores",
    );
    wasm_core_main_shadow_step.dependOn(&wasm_core_main_shadow_cmd.step);

    const wasm_feature_profiles_cmd = b.addSystemCommand(&.{
        "/usr/bin/env",
        home_tool,
        "run",
        "tools/wasm-feature-profiles.ts",
    });
    const wasm_conformance_matrix_cmd = b.addSystemCommand(&.{
        "/usr/bin/env",
        home_tool,
        "run",
        "tools/wasm-conformance-matrix.ts",
    });
    const wasm_feature_profiles_step = b.step(
        "wasm-feature-profiles-check",
        "Validate the pinned WebAssembly feature/profile registry",
    );
    wasm_feature_profiles_step.dependOn(&wasm_feature_profiles_cmd.step);
    wasm_feature_profiles_step.dependOn(&wasm_conformance_matrix_cmd.step);

    const release_compatibility_cmd = b.addSystemCommand(&.{
        "/usr/bin/env",
        home_tool,
        "run",
        "tools/release-compatibility.ts",
    });
    const release_compatibility_step = b.step(
        "release-compatibility-check",
        "Validate the #134 compatibility matrix and README removal gate",
    );
    release_compatibility_step.dependOn(&release_compatibility_cmd.step);

    const gc_relocation_inventory_cmd = b.addSystemCommand(&.{
        "/usr/bin/env",
        home_tool,
        "run",
        "tools/gc-relocation-inventory.ts",
    });
    const gc_relocation_inventory_step = b.step(
        "gc-relocation-inventory-check",
        "Validate the moving-GC pointer and relocation contract",
    );
    gc_relocation_inventory_step.dependOn(&gc_relocation_inventory_cmd.step);

    const vm_quickening_inventory_cmd = b.addSystemCommand(&.{
        "/usr/bin/env",
        home_tool,
        "run",
        "tools/vm-quickening-inventory.ts",
    });
    const vm_quickening_inventory_self_test = b.addSystemCommand(&.{
        "/usr/bin/env",
        home_tool,
        "run",
        "tools/vm-quickening-inventory.ts",
        "--self-test",
    });
    const vm_quickening_inventory_step = b.step(
        "vm-quickening-inventory-check",
        "Validate the guarded VM quickening and legacy-kernel inventory",
    );
    vm_quickening_inventory_step.dependOn(&vm_quickening_inventory_cmd.step);
    vm_quickening_inventory_step.dependOn(&vm_quickening_inventory_self_test.step);

    const release_ready_cmd = b.addSystemCommand(&.{
        "/usr/bin/env",
        home_tool,
        "run",
        "tools/release-compatibility.ts",
        "--release",
    });
    const release_ready_step = b.step(
        "release-ready",
        "Require every #134 compatibility gate to be green",
    );
    release_ready_step.dependOn(&release_ready_cmd.step);

    // Threads corpus: `zig build threads-test` runs the vendored WebKit
    // PR-249 thread tests (the green allowlist) against the Phase-6 API.
    // `-Dtsan` builds the corpus *and the engine it links* under
    // ThreadSanitizer — the issue #1 "whole-corpus TSan run" gate. It uses a
    // dedicated TSan-instrumented copy of the `js` module so the other
    // consumers of the shared `mod` are unaffected; off by default it is `mod`.
    const threads_js_mod = if (tsan) blk_threads: {
        const tm = b.createModule(.{
            .root_source_file = b.path("src/root.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .sanitize_thread = true,
            .imports = &.{
                .{ .name = "regex", .module = regex_mod },
                .{ .name = "gc", .module = gc_mod },
            },
        });
        tm.addOptions("private_abi_options", private_abi_options);
        tm.addOptions("engine_options", engine_options);
        break :blk_threads tm;
    } else mod;

    // Frontend/VM/concurrency semantic gates use an executable so importing the
    // production interpreter does not recursively link every inline unit test.
    // `-Dtest-filter` is a runtime case selector here, so changing it reuses
    // the same compiled binary instead of creating another cache-heavy image.
    const focused_engine_tests = b.addExecutable(.{
        .name = "focused-engine-tests",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/focused_engine_tests.zig"),
            .target = target,
            .optimize = optimize,
            .sanitize_thread = tsan,
            .imports = &.{.{ .name = "js", .module = threads_js_mod }},
        }),
    });
    for ([_]struct { step_name: []const u8, suite: []const u8, description: []const u8 }{
        .{ .step_name = "test-frontend", .suite = "frontend", .description = "Run focused production lexer/parser semantic tests" },
        .{ .step_name = "test-vm", .suite = "vm", .description = "Run focused production bytecode/VM semantic tests" },
        .{ .step_name = "test-runtime", .suite = "runtime", .description = "Run focused production runtime security tests" },
        .{ .step_name = "test-concurrency", .suite = "concurrency", .description = "Run focused production concurrency semantic tests" },
    }) |spec| {
        const run_focused_engine_tests = b.addRunArtifact(focused_engine_tests);
        run_focused_engine_tests.addArg(spec.suite);
        run_focused_engine_tests.setEnvironmentVariable("TZ", "UTC");
        if (test_filter) |filter| run_focused_engine_tests.addArg(filter);
        const focused_step = b.step(spec.step_name, spec.description);
        focused_step.dependOn(&run_focused_engine_tests.step);
    }
    const threads_test = b.addExecutable(.{
        .name = "threads-test",
        .root_module = b.createModule(.{
            .root_source_file = b.path("conformance/threads_test.zig"),
            .target = target,
            .optimize = optimize,
            .sanitize_thread = tsan,
            .imports = &.{.{ .name = "js", .module = threads_js_mod }},
        }),
    });
    const run_threads_test = b.addRunArtifact(threads_test);
    const threads_case = b.option([]const u8, "threads-case", "Run one vendored thread test path") orelse null;
    const threads_sweep = b.option(bool, "threads-sweep", "Run every vendored default-gate thread test") orelse false;
    const threads_parallel_js = b.option(bool, "threads-parallel-js", "Run threaded PR-249 cases with the test-only parallel_js GIL-removal mode") orelse false;
    const threads_shard_index = b.option(usize, "threads-shard-index", "Run only this zero-based threads-test shard index") orelse null;
    const threads_shard_count = b.option(usize, "threads-shard-count", "Split threads-test cases across this many shards") orelse null;
    const threads_runnable_slots = b.option(u64, "threads-runnable-slots", "Override runnable slots for small-host scheduler regressions") orelse null;
    // Machine-readable per-case execution record for #430: what a run actually
    // did with each file (mode, result, duration, optimizing-tier evidence), as
    // distinct from what `pr249-reference-inventory.json` says each file *is*.
    const threads_inventory = b.option([]const u8, "threads-inventory", "Write a per-case PR-249 execution inventory to this JSON path") orelse null;
    if (threads_inventory) |path| {
        run_threads_test.addArgs(&.{ "inventory", path });
    }
    if (threads_parallel_js) {
        run_threads_test.addArg("parallel-js");
    }
    if (threads_runnable_slots) |slots| {
        run_threads_test.addArgs(&.{ "runnable-slots", b.fmt("{d}", .{slots}) });
    }
    if (threads_sweep) {
        run_threads_test.addArg("sweep");
    } else if (threads_case) |case| {
        run_threads_test.addArgs(&.{ "one", case });
    }
    if (threads_shard_count) |count| {
        run_threads_test.addArgs(&.{
            "shard",
            b.fmt("{d}", .{threads_shard_index orelse 0}),
            b.fmt("{d}", .{count}),
        });
    }
    const threads_test_step = b.step("threads-test", "Run the vendored PR-249 threads corpus allowlist");
    if (threads_sweep and threads_case != null) {
        threads_test_step.dependOn(&b.addFail("conflicting options: -Dthreads-sweep=true cannot be combined with -Dthreads-case").step);
    } else if (threads_shard_index != null and threads_shard_count == null) {
        threads_test_step.dependOn(&b.addFail("-Dthreads-shard-index requires -Dthreads-shard-count").step);
    } else if (threads_shard_count != null and threads_case != null) {
        threads_test_step.dependOn(&b.addFail("conflicting options: -Dthreads-shard-count cannot be combined with -Dthreads-case").step);
    } else if (threads_shard_count) |count| {
        if (count == 0 or (threads_shard_index orelse 0) >= count) {
            threads_test_step.dependOn(&b.addFail("invalid threads-test shard specification: require count > 0 and index < count").step);
        } else {
            threads_test_step.dependOn(&run_threads_test.step);
        }
    } else {
        threads_test_step.dependOn(&run_threads_test.step);
    }

    // Compile-only: install the threads-test exe to zig-out/bin without running
    // it, so CI's whole-corpus no-GIL TSan sweep can invoke it directly at a
    // stable path — `zig build threads-test-bin -Dtsan=true` then
    // `./zig-out/bin/threads-test parallel-js one <path>` per case. Per-case
    // isolation sidesteps the cumulative-load OOM of a single allowlist-in-one-process
    // TSan run (TSan shadow memory grows across the whole allowlist).
    const threads_test_install = b.addInstallArtifact(threads_test, .{});
    const threads_test_bin_step = b.step("threads-test-bin", "Build the threads-test exe only (no run)");
    threads_test_bin_step.dependOn(&threads_test_install.step);

    const threads_reference_audit_cmd = b.addSystemCommand(&.{
        "/usr/bin/env",
        home_tool,
        "run",
        "tools/threads-reference-audit.ts",
        "--fail-on-uncategorized",
        "--check-inventory",
        "--self-test-inventory",
    });
    const threads_reference_audit_step = b.step("threads-reference-audit", "Audit promoted, blocked, and terminal PR-249 files");
    threads_reference_audit_step.dependOn(&threads_reference_audit_cmd.step);

    const threads_reference_probes_cmd = b.addSystemCommand(&.{
        "/usr/bin/env",
        home_tool,
        "run",
        "tools/threads-reference-audit.ts",
        "--fail-on-uncategorized",
        "--run-disposition-probes",
        "--expect-terminal-dispositions",
        "--skip-timeout-probes",
        "--probe-timeout",
        "20",
    });
    threads_reference_probes_cmd.step.dependOn(&threads_test_install.step);
    const threads_reference_probes_step = b.step("threads-reference-probes", "Verify quick PR-249 terminal dispositions");
    threads_reference_probes_step.dependOn(&threads_reference_probes_cmd.step);

    // Concurrent-JS fuzzer: `zig build threadfuzz [-Dtsan] [-Dfuzz-iters=N] [-Dfuzz-seed=S]`.
    // Generates random programs that share objects/arrays/closures/typed-arrays
    // across JS Threads and runs each in a GIL-free parallel context. Under
    // `-Dtsan` any unsynchronized engine access surfaces as a data race; it
    // links the same TSan-instrumented `js` module as the corpus gate. The
    // exe also installs to zig-out/bin so CI can shard seed ranges per-process
    // (TSan shadow memory grows across a long single-process run).
    const fuzz_iters = b.option(usize, "fuzz-iters", "threadfuzz: number of programs to generate") orelse 200;
    const fuzz_seed = b.option(usize, "fuzz-seed", "threadfuzz: base RNG seed") orelse 1;
    const fuzz_amplify = b.option(bool, "fuzz-amplify", "threadfuzz: high-contention profile (more threads, longer loops)") orelse false;
    const fuzz_broad = b.option(bool, "fuzz-broad", "threadfuzz: broad semantic profile (exceptions, waiters, cleanup, lifecycle)") orelse false;
    const fuzz_midgc = b.option(bool, "fuzz-midgc", "threadfuzz: mid-script parallel GC wait-pump, microtask churn, finalization asyncJoin/unregister cleanup, waitAsync/finalization cleanup, Condition.asyncWait/finalization cleanup, asyncHold throw/finalization cleanup, late asyncJoin fulfillment/rejection cleanup, creator-owned buffers plus script/module Worker clone/finalization cleanup, nested Thread asyncJoin cleanup, ThreadLocal lifecycle/finalization/termination cleanup and Thread.restrict lifecycle/finalization, sync-wait cleanup including property waitAsync timeout/live tickets plus script/module retained-SAB Worker overlap and same-primitive burst release, sync timeout exit, Atomics.Mutex.lockIfAvailable acquire/timeout cleanup, Atomics.Condition.wait notify/reacquire cleanup, asyncHold release/waiter cleanup, teardown-termination, promise-publication, script/module Worker/SAB cleanup, script/module Worker/thread finalization cleanup, Worker exception cleanup, Worker close/terminate drain/drop, script/module Worker terminate/finalization cleanup, script/module Worker Thread teardown cleanup, script/module Worker Condition.asyncWait teardown cleanup, script/module Worker waitAsync teardown cleanup, script/module Worker ThreadLocal/asyncHold teardown cleanup, and weak-collection cleanup profile") orelse false;
    const fuzz_lifecycle = b.option(bool, "fuzz-lifecycle", "threadfuzz: deterministic concurrent multi-context create/destroy, resizable ArrayBuffer/DataView no-GIL races, termination, pending reaction teardown, Worker/module-worker graph overlap, Worker/module-worker exception/finalization cleanup and script/module terminate/finalization plus terminate/thread teardown including script/module condition async plus script/module ThreadLocal/asyncHold/waiter teardown, ThreadLocal cleanup, ThreadLocal plus asyncHold release/waiter cleanup, and script/module waitAsync cleanup, Atomics.Mutex/Condition token waits plus lockIfAvailable acquire/timeout paths, script/module Worker/thread/finalization scheduling, asyncHold/Condition.asyncWait barging and cleanup, asyncHold throw/release/waiter cleanup, Promise microtask churn, late asyncJoin fulfillment/rejection cleanup, creator-owned buffer and script/module Worker clone/finalization lifetime, nested Thread asyncJoin cleanup, Thread.restrict/ThreadLocal isolation, Thread.restrict/ThreadLocal finalization cleanup, waitAsync/finalization cleanup, finalization cleanup/waiter/unregister, and exact script/module Worker close/terminate drain/drop lifecycle profile") orelse false;
    const fuzz_verify = b.option(bool, "fuzz-verify", "threadfuzz: deterministic-correctness mode (predict + check each result)") orelse false;
    const threadfuzz = b.addExecutable(.{
        .name = "threadfuzz",
        .root_module = b.createModule(.{
            .root_source_file = b.path("conformance/threadfuzz.zig"),
            .target = target,
            .optimize = optimize,
            .sanitize_thread = tsan,
            .imports = &.{.{ .name = "js", .module = threads_js_mod }},
        }),
    });
    const run_threadfuzz = b.addRunArtifact(threadfuzz);
    const fuzz_profile_count: usize = @as(usize, @intFromBool(fuzz_verify)) +
        @as(usize, @intFromBool(fuzz_lifecycle)) +
        @as(usize, @intFromBool(fuzz_midgc)) +
        @as(usize, @intFromBool(fuzz_broad)) +
        @as(usize, @intFromBool(fuzz_amplify));
    if (fuzz_verify) run_threadfuzz.addArg("verify") else if (fuzz_lifecycle) run_threadfuzz.addArg("lifecycle") else if (fuzz_midgc) run_threadfuzz.addArg("midgc") else if (fuzz_broad) run_threadfuzz.addArg("broad") else if (fuzz_amplify) run_threadfuzz.addArg("amplify");
    run_threadfuzz.addArgs(&.{ b.fmt("{d}", .{fuzz_iters}), b.fmt("{d}", .{fuzz_seed}) });
    const threadfuzz_step = b.step("threadfuzz", "Fuzz GIL-free parallel execution with random concurrent programs");
    if (fuzz_profile_count > 1) {
        threadfuzz_step.dependOn(&b.addFail("conflicting -Dfuzz-* profile options: select at most one profile").step);
    } else {
        threadfuzz_step.dependOn(&run_threadfuzz.step);
    }
    const threadfuzz_install = b.addInstallArtifact(threadfuzz, .{});
    const threadfuzz_bin_step = b.step("threadfuzz-bin", "Build the threadfuzz exe only (no run)");
    threadfuzz_bin_step.dependOn(&threadfuzz_install.step);

    // test262 ingestion: `zig build test262 [-Dtest262=<root>]` runs the real
    // tc39/test262 corpus through the engine and reports the (partial) pass
    // rate. The default root is the pinned `test262` git submodule, so we always
    // measure against upstream's latest (run `git submodule update --remote` to
    // bump it).
    const t262_root = b.option([]const u8, "test262", "Path to the test262 corpus root") orelse
        "test262";
    const t262_parallel = b.option(bool, "test262-parallel-js", "Run every test262 test in a GIL-free parallel context (exercises the parallel-mode locks + the GC across the whole language surface)") orelse false;
    const t262_options = b.addOptions();
    t262_options.addOption([]const u8, "root", t262_root);
    t262_options.addOption(bool, "parallel_js", t262_parallel);

    const test262 = b.addExecutable(.{
        .name = "test262",
        .root_module = b.createModule(.{
            .root_source_file = b.path("conformance/test262.zig"),
            .target = target,
            .optimize = optimize,
            .sanitize_thread = tsan,
            .imports = &.{.{ .name = "js", .module = mod }},
        }),
    });
    test262.root_module.addOptions("build_options", t262_options);
    const run_test262 = b.addRunArtifact(test262);
    const test262_step = b.step("test262", "Run the real test262 corpus and report pass rate");
    test262_step.dependOn(&run_test262.step);

    const test262_cli_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("conformance/test262_cli.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const run_test262_cli_tests = b.addRunArtifact(test262_cli_tests);
    const test262_cli_test_step = b.step("test262-cli-test", "Validate fail-closed test262 command-line dispatch");
    test262_cli_test_step.dependOn(&run_test262_cli_tests.step);
    test262_step.dependOn(&run_test262_cli_tests.step);

    // Compile-only: build the test262 runner exe without running the corpus, so
    // the `--worker`/`--diag` binary can be rebuilt fast during development.
    // Its small argument-contract test runs first but never opens the corpus.
    const test262_install = b.addInstallArtifact(test262, .{});
    const test262_bin_step = b.step("test262-bin", "Build the test262 runner and validate its CLI (no corpus run)");
    test262_bin_step.dependOn(&run_test262_cli_tests.step);
    test262_bin_step.dependOn(&test262_install.step);

    const displaynames_jsc_diff_cmd = b.addSystemCommand(&.{ "/usr/bin/env", home_tool, "run", "tools/intl-displaynames-jsc-diff.ts" });
    displaynames_jsc_diff_cmd.addArtifactArg(test262);
    const displaynames_jsc_diff_step = b.step(
        "intl-displaynames-jsc-diff",
        "Compare pinned Intl.DisplayNames controls with system JSC (macOS)",
    );
    displaynames_jsc_diff_step.dependOn(&displaynames_jsc_diff_cmd.step);

    // Real-corpus forced-tier witnesses for #465. test262 assertions provide
    // result/exception/side-effect/async-order oracles; required-bytecode turns
    // every compiler or nested-template fallback into a hard failure. PR-249
    // cases run with JIT disabled in both serialized and no-GIL modes. Chain the
    // three runners so their process cleanup can never interfere.
    const run_test262_vm_witness = b.addRunArtifact(test262);
    run_test262_vm_witness.addArgs(&.{
        "--vm-witness",
        "test/language/statements/try/dstr/obj-ptrn-rest-getter.js",
        "test/language/statements/try/dstr/ary-init-iter-close.js",
        "test/language/expressions/async-function/try-reject-finally-return.js",
        "test/staging/explicit-resource-management/await-using-mixed-throws-suppressed-error-from-sync-and-async-disposals.js",
    });
    const run_threads_vm_witness = b.addRunArtifact(threads_test);
    run_threads_vm_witness.addArgs(&.{
        "required-bytecode",
        "no-jit",
        "one",
        "lifecycle/join-semantics.js",
    });
    run_threads_vm_witness.step.dependOn(&run_test262_vm_witness.step);
    const run_threads_vm_witness_parallel = b.addRunArtifact(threads_test);
    run_threads_vm_witness_parallel.addArgs(&.{
        "parallel-js",
        "required-bytecode",
        "no-jit",
        "one",
        "lifecycle/join-semantics.js",
    });
    run_threads_vm_witness_parallel.step.dependOn(&run_threads_vm_witness.step);
    const vm_corpus_witness_step = b.step(
        "vm-corpus-witness",
        "Run forced tree-walker/VM test262 and serialized/no-GIL PR-249 witnesses",
    );
    vm_corpus_witness_step.dependOn(&run_threads_vm_witness_parallel.step);

    // THROWAWAY parse-failure diagnostic.
    const diag = b.addExecutable(.{
        .name = "diag",
        .root_module = b.createModule(.{
            .root_source_file = b.path("conformance/diag.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "js", .module = mod }},
        }),
    });
    diag.root_module.addOptions("build_options", t262_options);
    const run_diag = b.addRunArtifact(diag);
    const diag_step = b.step("diag", "Throwaway parse-failure diagnostic");
    diag_step.dependOn(&run_diag.step);
    const diag_install = b.addInstallArtifact(diag, .{});
    const diag_bin_step = b.step("diag-bin", "Build the diagnostic runner exe only (no run)");
    diag_bin_step.dependOn(&diag_install.step);

    // THROWAWAY negative-axis (missing early-error) diagnostic.
    const negdiag = b.addExecutable(.{
        .name = "negdiag",
        .root_module = b.createModule(.{
            .root_source_file = b.path("conformance/negdiag.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "js", .module = mod }},
        }),
    });
    negdiag.root_module.addOptions("build_options", t262_options);
    const negdiag_install = b.addInstallArtifact(negdiag, .{});
    const negdiag_bin_step = b.step("negdiag-bin", "Build the negative-axis diagnostic exe only (no run)");
    negdiag_bin_step.dependOn(&negdiag_install.step);

    // Benchmarks: `zig build bench` times the VM against the tree-walker.
    // ReleaseFast so the numbers reflect real performance, not Debug overhead.
    // Ensure zig-regex and zig-gc are also built ReleaseFast even when the outer
    // `zig build` invocation leaves `-Doptimize` at its Debug default.
    const bench_regex_mod = if (optimize == .fast and !tsan)
        regex_mod
    else
        b.dependency("zig_regex", .{ .target = target, .optimize = std.builtin.OptimizeMode.fast }).module("regex");
    const bench_gc_mod = if (optimize == .fast and !tsan)
        gc_mod
    else
        b.dependency("zig_gc", .{ .target = target, .optimize = std.builtin.OptimizeMode.fast }).module("gc");
    const bench_js_mod = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = std.builtin.OptimizeMode.fast,
        .link_libc = true,
        .imports = &.{
            .{ .name = "regex", .module = bench_regex_mod },
            .{ .name = "gc", .module = bench_gc_mod },
        },
    });
    bench_js_mod.addOptions("private_abi_options", private_abi_options);
    bench_js_mod.addOptions("engine_options", engine_options);
    const bench = b.addExecutable(.{
        .name = "bench",
        .root_module = b.createModule(.{
            .root_source_file = b.path("bench/main.zig"),
            .target = target,
            .optimize = std.builtin.OptimizeMode.fast,
            .imports = &.{.{ .name = "js", .module = bench_js_mod }},
        }),
    });
    const run_bench = b.addRunArtifact(bench);
    run_bench.has_side_effects = true;
    const bench_step = b.step("bench", "Benchmark the bytecode VM against the tree-walker");
    bench_step.dependOn(&run_bench.step);

    // The first independent-suite engine adapter is its own process and links
    // only zig-js. The run step is deliberately opt-in: it consumes an exact
    // out-of-tree checkout only after the offline identity audit above passes.
    const independent_suite_zig_js = b.addExecutable(.{
        .name = "independent-suite-zig-js",
        .root_module = b.createModule(.{
            .root_source_file = b.path("bench/independent_suite_zig_js.zig"),
            .target = target,
            .optimize = std.builtin.OptimizeMode.fast,
            .link_libc = true,
            .imports = &.{.{ .name = "js", .module = bench_js_mod }},
        }),
    });
    const independent_suite_zig_js_self_test = b.addRunArtifact(independent_suite_zig_js);
    independent_suite_zig_js_self_test.addArg("--self-test");
    independent_suite_zig_js_self_test.setEnvironmentVariable("TZ", "UTC");
    independent_suite_zig_js_self_test.setEnvironmentVariable("LC_ALL", "C");
    independent_suite_zig_js_self_test.setEnvironmentVariable("LANG", "C");
    const install_independent_suite_zig_js = b.addInstallArtifact(independent_suite_zig_js, .{});
    const independent_suite_zig_js_bin_step = b.step("independent-suite-zig-js-bin", "Build the isolated zig-js independent-suite adapter");
    independent_suite_zig_js_bin_step.dependOn(&install_independent_suite_zig_js.step);

    // The system-JSC adapter is a distinct executable linked only to the real
    // platform framework. This preserves the cross-engine symbol boundary even
    // though zig-js exports a public JSC-shaped C API of its own.
    const independent_suite_jsc_bin_step = b.step("independent-suite-jsc-bin", "Build the isolated system-JSC independent-suite adapter (macOS)");
    const independent_suite_jsc_step = b.step("independent-suite-jsc", "Run one pinned Octane row through the isolated system-JSC adapter (macOS)");
    const independent_suite_jsc_self_test_step = b.step("independent-suite-jsc-self-test", "Test the isolated system-JSC adapter when available");
    const independent_suite_octane_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("bench/independent_suite_octane.zig"),
            .target = target,
            .optimize = std.builtin.OptimizeMode.debug,
        }),
    });
    const run_independent_suite_octane_tests = b.addRunArtifact(independent_suite_octane_tests);
    independent_suite_jsc_self_test_step.dependOn(&run_independent_suite_octane_tests.step);
    const independent_suite_row = b.option([]const u8, "independent-suite-row", "Applicable independent-suite row id") orelse "richards";
    const independent_suite_timeout_ms = b.option(u32, "independent-suite-timeout-ms", "Timeout for each isolated child process") orelse 900_000;
    if (target.result.os.tag == .macos) {
        const independent_suite_jsc = b.addExecutable(.{
            .name = "independent-suite-jsc",
            .root_module = b.createModule(.{
                .root_source_file = b.path("bench/independent_suite_jsc.zig"),
                .target = target,
                .optimize = std.builtin.OptimizeMode.fast,
                .link_libc = true,
            }),
        });
        independent_suite_jsc.root_module.linkFramework("JavaScriptCore", .{});
        const install_independent_suite_jsc = b.addInstallArtifact(independent_suite_jsc, .{});
        independent_suite_jsc_bin_step.dependOn(&install_independent_suite_jsc.step);
        const self_test = b.addRunArtifact(independent_suite_jsc);
        self_test.addArg("--self-test");
        self_test.setEnvironmentVariable("TZ", "UTC");
        self_test.setEnvironmentVariable("LC_ALL", "C");
        self_test.setEnvironmentVariable("LANG", "C");
        independent_suite_jsc_self_test_step.dependOn(&self_test.step);
        if (independent_suite_checkout) |checkout| {
            if (b.option([]const u8, "independent-suite-jsc-adapter-revision", "Exact zig-js source revision represented by the system-JSC adapter")) |revision| {
                const run = b.addRunArtifact(independent_suite_jsc);
                run.setEnvironmentVariable("TZ", "UTC");
                run.setEnvironmentVariable("LC_ALL", "C");
                run.setEnvironmentVariable("LANG", "C");
                run.addArgs(&.{
                    checkout,
                    independent_suite_row,
                    revision,
                });
                run.step.dependOn(&run_independent_suite_audit.step);
                independent_suite_jsc_step.dependOn(&run.step);
            } else {
                const missing_revision = b.addFail("independent-suite-jsc requires -Dindependent-suite-jsc-adapter-revision=<40-hex-commit>");
                independent_suite_jsc_step.dependOn(&missing_revision.step);
            }
        } else {
            const missing_checkout = b.addFail("independent-suite-jsc requires -Dindependent-suite-checkout=<verified-out-of-tree-path>");
            independent_suite_jsc_step.dependOn(&missing_checkout.step);
        }
    } else {
        const unsupported_bin = b.addFail("independent-suite-jsc-bin requires the macOS system JavaScriptCore framework");
        independent_suite_jsc_bin_step.dependOn(&unsupported_bin.step);
        const unsupported_run = b.addFail("independent-suite-jsc requires the macOS system JavaScriptCore framework");
        independent_suite_jsc_step.dependOn(&unsupported_run.step);
    }

    // Optional independently installed Node/V8 control. The engine is named
    // Node/V8 explicitly: it is neither a standalone d8 shell nor a browser.
    const independent_suite_node_v8_self_test = b.addSystemCommand(&.{ "/usr/bin/env", "node" });
    independent_suite_node_v8_self_test.addFileArg(b.path("bench/independent_suite_node_v8.js"));
    independent_suite_node_v8_self_test.addArg("--self-test");
    independent_suite_node_v8_self_test.setEnvironmentVariable("TZ", "UTC");
    independent_suite_node_v8_self_test.setEnvironmentVariable("LC_ALL", "C");
    independent_suite_node_v8_self_test.setEnvironmentVariable("LANG", "C");
    const independent_suite_node_v8_self_test_step = b.step("independent-suite-node-v8-self-test", "Test the optional independently installed Node/V8 adapter");
    independent_suite_node_v8_self_test_step.dependOn(&independent_suite_node_v8_self_test.step);
    const independent_suite_node_v8_step = b.step("independent-suite-node-v8", "Run one pinned Octane row through an independently installed Node/V8 runtime");
    if (independent_suite_checkout) |checkout| {
        if (b.option([]const u8, "independent-suite-node-v8-adapter-revision", "Exact zig-js source revision represented by the Node/V8 adapter")) |revision| {
            const run_node_v8 = b.addSystemCommand(&.{ "/usr/bin/env", "node" });
            run_node_v8.addFileArg(b.path("bench/independent_suite_node_v8.js"));
            run_node_v8.addArgs(&.{
                checkout,
                independent_suite_row,
                revision,
                "score",
            });
            run_node_v8.setEnvironmentVariable("TZ", "UTC");
            run_node_v8.setEnvironmentVariable("LC_ALL", "C");
            run_node_v8.setEnvironmentVariable("LANG", "C");
            run_node_v8.step.dependOn(&run_independent_suite_audit.step);
            independent_suite_node_v8_step.dependOn(&run_node_v8.step);
        } else {
            const missing_revision = b.addFail("independent-suite-node-v8 requires -Dindependent-suite-node-v8-adapter-revision=<40-hex-commit>");
            independent_suite_node_v8_step.dependOn(&missing_revision.step);
        }
    } else {
        const missing_checkout = b.addFail("independent-suite-node-v8 requires -Dindependent-suite-checkout=<verified-out-of-tree-path>");
        independent_suite_node_v8_step.dependOn(&missing_checkout.step);
    }

    const independent_suite_zig_js_revision = b.option([]const u8, "independent-suite-zig-js-revision", "Exact zig-js source revision represented by the runner");
    const independent_suite_zig_js_step = b.step("independent-suite-zig-js", "Run one pinned Octane row through the isolated zig-js adapter");
    if (independent_suite_checkout) |checkout| {
        if (independent_suite_zig_js_revision) |revision| {
            const run_independent_suite_zig_js = b.addRunArtifact(independent_suite_zig_js);
            run_independent_suite_zig_js.setEnvironmentVariable("TZ", "UTC");
            run_independent_suite_zig_js.setEnvironmentVariable("LC_ALL", "C");
            run_independent_suite_zig_js.setEnvironmentVariable("LANG", "C");
            run_independent_suite_zig_js.addArgs(&.{
                checkout,
                independent_suite_row,
                b.option([]const u8, "independent-suite-mode", "Independent-suite run mode: score or attribution") orelse "score",
                revision,
            });
            run_independent_suite_zig_js.step.dependOn(&run_independent_suite_audit.step);
            independent_suite_zig_js_step.dependOn(&run_independent_suite_zig_js.step);
        } else {
            const missing_revision = b.addFail("independent-suite-zig-js requires -Dindependent-suite-zig-js-revision=<40-hex-commit>");
            independent_suite_zig_js_step.dependOn(&missing_revision.step);
        }
    } else {
        const missing_checkout = b.addFail("independent-suite-zig-js requires -Dindependent-suite-checkout=<verified-out-of-tree-path>");
        independent_suite_zig_js_step.dependOn(&missing_checkout.step);
    }

    // The collector keeps every child process result and atomically checkpoints
    // an out-of-tree artifact after each sample. A failed applicable row makes
    // the final aggregate unavailable and the step nonzero, after preserving
    // the complete failure record.
    const independent_suite_collect_step = b.step("independent-suite-collect", "Collect repeated isolated Octane samples into a durable external artifact");
    if (independent_suite_checkout) |checkout| {
        if (independent_suite_zig_js_revision) |revision| {
            if (b.option([]const u8, "independent-suite-collection-out", "Absolute artifact path outside the zig-js worktree")) |output| {
                const collect = b.addSystemCommand(&.{ "/usr/bin/env", home_tool, "run", "tools/independent-suite-collector.ts" });
                collect.addArtifactArg(independent_suite_zig_js);
                collect.addArgs(&.{
                    checkout,
                    revision,
                    "--output",
                    output,
                    "--score-samples",
                    b.fmt("{d}", .{b.option(u32, "independent-suite-score-samples", "Repeated score samples per applicable row") orelse 7}),
                    "--attribution-samples",
                    b.fmt("{d}", .{b.option(u32, "independent-suite-attribution-samples", "Separate attribution samples per applicable row") orelse 1}),
                    "--host-class",
                    b.option([]const u8, "independent-suite-host-class", "Collection host class: diagnostic or quiet_reference") orelse "diagnostic",
                    "--timeout-ms",
                    b.fmt("{d}", .{independent_suite_timeout_ms}),
                });
                collect.step.dependOn(&run_independent_suite_audit.step);
                independent_suite_collect_step.dependOn(&collect.step);
            } else {
                const missing_output = b.addFail("independent-suite-collect requires -Dindependent-suite-collection-out=<absolute-path-outside-zig-js>");
                independent_suite_collect_step.dependOn(&missing_output.step);
            }
        } else {
            const missing_revision = b.addFail("independent-suite-collect requires -Dindependent-suite-zig-js-revision=<40-hex-commit>");
            independent_suite_collect_step.dependOn(&missing_revision.step);
        }
    } else {
        const missing_checkout = b.addFail("independent-suite-collect requires -Dindependent-suite-checkout=<verified-out-of-tree-path>");
        independent_suite_collect_step.dependOn(&missing_checkout.step);
    }

    const independent_suite_recognizer_step = b.step("independent-suite-recognizer", "Pair exact and source-hash-mutated Octane attribution diagnostics");
    if (independent_suite_checkout) |checkout| {
        if (independent_suite_zig_js_revision) |revision| {
            if (b.option([]const u8, "independent-suite-recognizer-out", "Absolute recognizer artifact path outside the zig-js worktree")) |output| {
                const recognizer = b.addSystemCommand(&.{ "/usr/bin/env", home_tool, "run", "tools/independent-suite-recognizer.ts" });
                recognizer.addArtifactArg(independent_suite_zig_js);
                recognizer.addArgs(&.{
                    checkout,
                    revision,
                    output,
                    b.fmt("{d}", .{independent_suite_timeout_ms}),
                });
                recognizer.step.dependOn(&run_independent_suite_audit.step);
                independent_suite_recognizer_step.dependOn(&recognizer.step);
            } else {
                const missing_output = b.addFail("independent-suite-recognizer requires -Dindependent-suite-recognizer-out=<absolute-path-outside-zig-js>");
                independent_suite_recognizer_step.dependOn(&missing_output.step);
            }
        } else {
            const missing_revision = b.addFail("independent-suite-recognizer requires -Dindependent-suite-zig-js-revision=<40-hex-commit>");
            independent_suite_recognizer_step.dependOn(&missing_revision.step);
        }
    } else {
        const missing_checkout = b.addFail("independent-suite-recognizer requires -Dindependent-suite-checkout=<verified-out-of-tree-path>");
        independent_suite_recognizer_step.dependOn(&missing_checkout.step);
    }

    // Reproducible engine comparison against the system JavaScriptCore. The
    // runners are deliberately separate executables so zig-js's JSC-shaped C
    // exports cannot interpose on the real framework symbols. Home TypeScript
    // only orchestrates runs, validates checksums, and renders raw/report data.
    const build_feedback_test = b.addSystemCommand(&.{ "/usr/bin/env", home_tool, "run", "tools/build-feedback.ts", "--self-test" });
    const benchmark_harness_self_tests = b.addSystemCommand(&.{ "/usr/bin/env", home_tool, "run", "tools/benchmark-harness-self-tests.ts", "--self-test" });
    benchmark_harness_self_tests.setName("benchmark harness self-tests (19 validators, one Home compile)");
    const optimizer_release_inventory_check = b.addSystemCommand(&.{ "/usr/bin/env", home_tool, "run", "tools/optimizer-release-inventory.ts" });
    const comparison_harness_test_step = b.step("benchmark-comparison-test", "Test benchmark matrix validation without running benchmarks");
    comparison_harness_test_step.dependOn(&benchmark_harness_self_tests.step);
    comparison_harness_test_step.dependOn(&run_independent_suite_audit.step);
    comparison_harness_test_step.dependOn(&run_independent_suite_audit_tests.step);
    comparison_harness_test_step.dependOn(&independent_suite_zig_js_self_test.step);
    comparison_harness_test_step.dependOn(independent_suite_jsc_self_test_step);
    comparison_harness_test_step.dependOn(&vm_quickening_inventory_cmd.step);
    comparison_harness_test_step.dependOn(&vm_quickening_inventory_self_test.step);
    const optimizer_release_inventory_step = b.step("optimizer-release-inventory-check", "Validate the optimizer backend, correctness, sanitizer, and performance evidence");
    optimizer_release_inventory_step.dependOn(&optimizer_release_inventory_check.step);

    const build_feedback_test_step = b.step("build-feedback-test", "Test build feedback evidence parsing and validation");
    build_feedback_test_step.dependOn(&build_feedback_test.step);
    const build_feedback_step = b.step("build-feedback", "Measure clean, incremental, focused, full, and TSan build feedback");
    if (b.option([]const u8, "build-feedback-raw-out", "Build feedback raw JSON output")) |raw_out| {
        if (b.option([]const u8, "build-feedback-markdown-out", "Build feedback Markdown output")) |markdown_out| {
            const collect_build_feedback = b.addSystemCommand(&.{ "/usr/bin/env", home_tool, "run", "tools/build-feedback.ts", "--zig", b.graph.zig_exe, "--raw-out", raw_out, "--markdown-out", markdown_out });
            if (b.option(usize, "build-feedback-samples", "Sequential sample count for every build feedback phase")) |samples| {
                collect_build_feedback.addArgs(&.{ "--samples", b.fmt("{d}", .{samples}) });
            }
            if (b.option(usize, "build-feedback-jobs", "Full unit shard count in the build feedback matrix")) |jobs| {
                collect_build_feedback.addArgs(&.{ "--jobs", b.fmt("{d}", .{jobs}) });
            }
            collect_build_feedback.has_side_effects = true;
            build_feedback_step.dependOn(&collect_build_feedback.step);
        } else {
            const missing_markdown = b.addFail("build-feedback requires -Dbuild-feedback-markdown-out=<path>");
            build_feedback_step.dependOn(&missing_markdown.step);
        }
    } else {
        const missing_raw = b.addFail("build-feedback requires -Dbuild-feedback-raw-out=<path>");
        build_feedback_step.dependOn(&missing_raw.step);
    }

    const comparison_step = b.step("benchmark-comparison", "Compare zig-js direct/independent/shared throughput with system JavaScriptCore (macOS)");
    const representative_step = b.step("representative-benchmark", "Run the versioned representative zig-js / system-JSC matrix (macOS)");
    const representative_attribution_step = b.step("representative-tier-attribution", "Record representative base/variant execution-tier attribution (macOS)");
    const instrumentation_overhead_step = b.step("instrumentation-overhead", "Measure execution-attribution overhead and counter capabilities (macOS)");
    const comparison_bin_step = b.step("benchmark-comparison-bin", "Build the zig-js and system-JSC comparison runners (macOS)");
    const frontend_parse_benchmark = b.addExecutable(.{
        .name = "frontend-parse-benchmark",
        .root_module = b.createModule(.{
            .root_source_file = b.path("bench/frontend_parse.zig"),
            .target = target,
            .optimize = std.builtin.OptimizeMode.fast,
            .link_libc = target.result.os.tag == .macos,
            .imports = &.{.{ .name = "js", .module = bench_js_mod }},
        }),
    });
    if (target.result.os.tag == .macos) {
        frontend_parse_benchmark.root_module.addCSourceFile(.{
            .file = b.path("bench/benchmark_thermal_state.m"),
            .flags = &.{"-fobjc-arc"},
        });
        frontend_parse_benchmark.root_module.linkFramework("Foundation", .{});
    }
    const install_frontend_parse_benchmark = b.addInstallArtifact(frontend_parse_benchmark, .{});
    const frontend_parse_benchmark_step = b.step("frontend-parse-benchmark-bin", "Build the parse and compile frontend growth runner");
    frontend_parse_benchmark_step.dependOn(&install_frontend_parse_benchmark.step);
    const compiler_pressure_benchmark = b.addExecutable(.{
        .name = "compiler-pressure-benchmark",
        .root_module = b.createModule(.{
            .root_source_file = b.path("bench/compiler_pressure.zig"),
            .target = target,
            .optimize = std.builtin.OptimizeMode.fast,
            .link_libc = true,
            .imports = &.{.{ .name = "js", .module = bench_js_mod }},
        }),
    });
    const install_compiler_pressure_benchmark = b.addInstallArtifact(compiler_pressure_benchmark, .{});
    const compiler_pressure_benchmark_bin_step = b.step("compiler-pressure-benchmark-bin", "Build the synchronous compiler pressure runner");
    compiler_pressure_benchmark_bin_step.dependOn(&install_compiler_pressure_benchmark.step);
    const run_compiler_pressure_self_test = b.addRunArtifact(compiler_pressure_benchmark);
    run_compiler_pressure_self_test.addArg("--self-test");
    const compiler_pressure_harness_self_test = b.addSystemCommand(&.{ "/usr/bin/env", home_tool, "run", "tools/compiler-pressure-benchmark.ts", "--self-test" });
    const compiler_pressure_benchmark_test_step = b.step("compiler-pressure-benchmark-test", "Validate compiler pressure checksums and JIT controls");
    compiler_pressure_benchmark_test_step.dependOn(&run_compiler_pressure_self_test.step);
    compiler_pressure_benchmark_test_step.dependOn(&compiler_pressure_harness_self_test.step);
    const compiler_pressure_benchmark_step = b.step("compiler-pressure-benchmark", "Publish synchronous compiler pressure evidence");
    if (b.option([]const u8, "compiler-pressure-raw-out", "Write raw compiler pressure samples to this JSON path")) |raw_out| {
        if (b.option([]const u8, "compiler-pressure-markdown-out", "Write the compiler pressure report to this Markdown path")) |markdown_out| {
            const collect_compiler_pressure = b.addSystemCommand(&.{ "/usr/bin/env", home_tool, "run", "tools/compiler-pressure-benchmark.ts", "--runner" });
            collect_compiler_pressure.addArtifactArg(compiler_pressure_benchmark);
            collect_compiler_pressure.addArgs(&.{ "--zig", b.graph.zig_exe, "--raw-out", raw_out, "--markdown-out", markdown_out });
            if (b.option(usize, "compiler-pressure-samples", "Fresh-process samples per compiler pressure row")) |samples|
                collect_compiler_pressure.addArgs(&.{ "--samples", b.fmt("{d}", .{samples}) });
            if (b.option(usize, "compiler-pressure-warmups", "Discarded fresh-process warmups per compiler pressure row")) |warmups|
                collect_compiler_pressure.addArgs(&.{ "--warmups", b.fmt("{d}", .{warmups}) });
            collect_compiler_pressure.has_side_effects = true;
            compiler_pressure_benchmark_step.dependOn(&collect_compiler_pressure.step);
        } else {
            compiler_pressure_benchmark_step.dependOn(&b.addFail("compiler-pressure-benchmark requires -Dcompiler-pressure-markdown-out=<path>").step);
        }
    } else {
        compiler_pressure_benchmark_step.dependOn(&b.addFail("compiler-pressure-benchmark requires -Dcompiler-pressure-raw-out=<path>").step);
    }
    if (target.result.os.tag == .macos) {
        const comparison_zig_js = b.addExecutable(.{
            .name = "bench-comparison-zig-js",
            .root_module = b.createModule(.{
                .root_source_file = b.path("bench/comparison_zig_js.zig"),
                .target = target,
                .optimize = std.builtin.OptimizeMode.fast,
                .link_libc = true,
                .imports = &.{.{ .name = "js", .module = bench_js_mod }},
            }),
        });
        comparison_zig_js.root_module.addCSourceFile(.{
            .file = b.path("bench/benchmark_thermal_state.m"),
            .flags = &.{"-fobjc-arc"},
        });
        comparison_zig_js.root_module.linkFramework("Foundation", .{});
        const comparison_jsc = b.addExecutable(.{
            .name = "bench-comparison-jsc",
            .root_module = b.createModule(.{
                .root_source_file = b.path("bench/comparison_jsc.zig"),
                .target = target,
                .optimize = std.builtin.OptimizeMode.fast,
                .link_libc = true,
            }),
        });
        comparison_jsc.root_module.linkFramework("JavaScriptCore", .{});

        const run_comparison = b.addSystemCommand(&.{ "/usr/bin/env", home_tool, "run", "tools/benchmark-comparison.ts" });
        run_comparison.addArtifactArg(comparison_zig_js);
        run_comparison.addArtifactArg(comparison_jsc);
        if (b.option(usize, "benchmark-comparison-samples", "Full comparison samples per matrix row")) |samples| {
            run_comparison.addArgs(&.{ "--samples", b.fmt("{d}", .{samples}) });
        }
        if (b.option([]const u8, "benchmark-comparison-lanes", "Comma-separated comparison lane counts above one")) |lanes| {
            run_comparison.addArgs(&.{ "--lanes", lanes });
        }
        if (b.option(bool, "benchmark-comparison-quick", "Run one reduced-size comparison sample for harness validation") orelse false)
            run_comparison.addArg("--quick");
        if (b.option([]const u8, "benchmark-comparison-raw-out", "Write raw comparison samples to this TSV path")) |path| {
            run_comparison.addArgs(&.{ "--raw-out", path });
        }
        if (b.option([]const u8, "benchmark-comparison-markdown-out", "Write the rendered comparison report to this Markdown path")) |path| {
            run_comparison.addArgs(&.{ "--markdown-out", path });
        }
        run_comparison.has_side_effects = true;
        comparison_step.dependOn(&run_comparison.step);

        const run_representative = b.addSystemCommand(&.{ "/usr/bin/env", home_tool, "run", "tools/representative-benchmark.ts" });
        run_representative.addArtifactArg(comparison_zig_js);
        run_representative.addArtifactArg(comparison_jsc);
        if (b.option(usize, "representative-benchmark-samples", "Full representative samples per matrix row")) |samples| {
            run_representative.addArgs(&.{ "--samples", b.fmt("{d}", .{samples}) });
        }
        if (b.option([]const u8, "representative-benchmark-lanes", "Comma-separated representative lane counts above one")) |lanes| {
            run_representative.addArgs(&.{ "--lanes", lanes });
        }
        if (b.option([]const u8, "representative-benchmark-families", "Comma-separated frozen representative families to collect")) |families| {
            run_representative.addArgs(&.{ "--families", families });
        }
        if (b.option([]const u8, "representative-benchmark-zig-gc-repo", "Git checkout used to build the representative zig-gc dependency")) |path| {
            run_representative.addArgs(&.{ "--zig-gc-repo", path });
        }
        if (b.option([]const u8, "representative-benchmark-zig-regex-repo", "Git checkout used to build the representative zig-regex dependency")) |path| {
            run_representative.addArgs(&.{ "--zig-regex-repo", path });
        }
        if (b.option(bool, "representative-benchmark-quick", "Run one reduced representative validation sample") orelse false)
            run_representative.addArg("--quick");
        if (b.option([]const u8, "representative-benchmark-raw-out", "Write raw representative samples to this TSV path")) |path| {
            run_representative.addArgs(&.{ "--raw-out", path });
        }
        if (b.option([]const u8, "representative-benchmark-tier-attribution-out", "Write representative tier-attribution snapshots to this JSON path")) |path| {
            run_representative.addArgs(&.{ "--tier-attribution-out", path });
        }
        if (b.option([]const u8, "representative-benchmark-markdown-out", "Write the representative report to this Markdown path")) |path| {
            run_representative.addArgs(&.{ "--markdown-out", path });
        }
        run_representative.has_side_effects = true;
        representative_step.dependOn(&run_representative.step);

        const run_representative_attribution = b.addSystemCommand(&.{ "/usr/bin/env", home_tool, "run", "tools/representative-tier-attribution.ts", "--runner" });
        run_representative_attribution.addArtifactArg(comparison_zig_js);
        if (b.option(bool, "representative-tier-attribution-quick", "Use reduced representative jobs for tier attribution") orelse false)
            run_representative_attribution.addArg("--quick");
        if (b.option([]const u8, "representative-tier-attribution-out", "Write raw representative tier-attribution snapshots to this JSON path")) |path|
            run_representative_attribution.addArgs(&.{ "--out", path });
        if (b.option([]const u8, "representative-tier-attribution-markdown-out", "Write the representative tier-attribution report to this Markdown path")) |path|
            run_representative_attribution.addArgs(&.{ "--markdown-out", path });
        run_representative_attribution.has_side_effects = true;
        representative_attribution_step.dependOn(&run_representative_attribution.step);

        const run_instrumentation_overhead = b.addSystemCommand(&.{ "/usr/bin/env", home_tool, "run", "tools/instrumentation-overhead.ts" });
        run_instrumentation_overhead.addArtifactArg(comparison_zig_js);
        if (b.option(bool, "instrumentation-overhead-quick", "Use reduced work and two overhead pairs") orelse false)
            run_instrumentation_overhead.addArg("--quick");
        if (b.option(usize, "instrumentation-overhead-pairs", "Alternating disabled/enabled overhead pairs")) |pairs|
            run_instrumentation_overhead.addArgs(&.{ "--pairs", b.fmt("{d}", .{pairs}) });
        if (b.option([]const u8, "instrumentation-overhead-host-class", "Overhead host class: diagnostic or quiet_reference")) |host_class|
            run_instrumentation_overhead.addArgs(&.{ "--host-class", host_class });
        if (b.option([]const u8, "instrumentation-overhead-profile", "Instrumentation profile: execution_attribution or native_observability")) |profile|
            run_instrumentation_overhead.addArgs(&.{ "--instrumentation", profile });
        if (b.option([]const u8, "instrumentation-overhead-workload", "Representative workload used by the overhead fixture")) |workload|
            run_instrumentation_overhead.addArgs(&.{ "--workload", workload });
        if (b.option([]const u8, "instrumentation-overhead-raw-out", "Write raw instrumentation-overhead samples to this JSON path")) |path|
            run_instrumentation_overhead.addArgs(&.{ "--raw-out", path });
        if (b.option([]const u8, "instrumentation-overhead-markdown-out", "Write the instrumentation-overhead report to this Markdown path")) |path|
            run_instrumentation_overhead.addArgs(&.{ "--markdown-out", path });
        run_instrumentation_overhead.has_side_effects = true;
        instrumentation_overhead_step.dependOn(&run_instrumentation_overhead.step);

        const run_wasm_threads_benchmark = b.addSystemCommand(&.{ "/usr/bin/env", home_tool, "run", "tools/wasm-threads-benchmark.ts" });
        run_wasm_threads_benchmark.addArtifactArg(comparison_zig_js);
        run_wasm_threads_benchmark.addArtifactArg(comparison_jsc);
        if (b.option(usize, "wasm-threads-benchmark-samples", "WebAssembly Threads samples per matrix row")) |samples| {
            run_wasm_threads_benchmark.addArgs(&.{ "--samples", b.fmt("{d}", .{samples}) });
        }
        if (b.option([]const u8, "wasm-threads-benchmark-lanes", "Comma-separated even WebAssembly Threads worker counts")) |lanes| {
            run_wasm_threads_benchmark.addArgs(&.{ "--lanes", lanes });
        }
        if (b.option(bool, "wasm-threads-benchmark-quick", "Run one reduced WebAssembly Threads sample") orelse false)
            run_wasm_threads_benchmark.addArg("--quick");
        if (b.option([]const u8, "wasm-threads-benchmark-raw-out", "Write raw WebAssembly Threads samples to this TSV path")) |path| {
            run_wasm_threads_benchmark.addArgs(&.{ "--raw-out", path });
        }
        if (b.option([]const u8, "wasm-threads-benchmark-markdown-out", "Write the WebAssembly Threads report to this Markdown path")) |path| {
            run_wasm_threads_benchmark.addArgs(&.{ "--markdown-out", path });
        }
        run_wasm_threads_benchmark.has_side_effects = true;
        const wasm_threads_benchmark_step = b.step("wasm-threads-benchmark", "Benchmark WebAssembly atomic and wait/notify scaling with the system-JSC boundary");
        wasm_threads_benchmark_step.dependOn(&run_wasm_threads_benchmark.step);

        const install_comparison_zig_js = b.addInstallArtifact(comparison_zig_js, .{});
        const install_comparison_jsc = b.addInstallArtifact(comparison_jsc, .{});
        comparison_bin_step.dependOn(&install_comparison_zig_js.step);
        comparison_bin_step.dependOn(&install_comparison_jsc.step);
    } else {
        const unsupported = b.addFail("benchmark-comparison requires the macOS system JavaScriptCore framework");
        comparison_step.dependOn(&unsupported.step);
        representative_step.dependOn(&unsupported.step);
        representative_attribution_step.dependOn(&unsupported.step);
        instrumentation_overhead_step.dependOn(&unsupported.step);
        comparison_bin_step.dependOn(&unsupported.step);
        const wasm_threads_unsupported = b.addFail("wasm-threads-benchmark requires the macOS system JavaScriptCore framework");
        const wasm_threads_benchmark_step = b.step("wasm-threads-benchmark", "Benchmark WebAssembly atomic and wait/notify scaling with the system-JSC boundary");
        wasm_threads_benchmark_step.dependOn(&wasm_threads_unsupported.step);
    }

    // Thread contention profile: compare the no-GIL shared-realm default against
    // the `.gil = true` fallback across hot shared structures. This is a local
    // performance tool, not a correctness gate.
    const threads_profile_debug = b.option(bool, "threads-profile-debug", "Build threads-profile in Debug mode for crash diagnosis") orelse false;
    const threads_profile = b.addExecutable(.{
        .name = "threads-profile",
        .root_module = b.createModule(.{
            .root_source_file = b.path("bench/threads.zig"),
            .target = target,
            .optimize = if (threads_profile_debug) std.builtin.OptimizeMode.debug else std.builtin.OptimizeMode.fast,
            .sanitize_thread = if (threads_profile_debug) tsan else false,
            .imports = &.{.{ .name = "js", .module = if (threads_profile_debug) mod else bench_js_mod }},
        }),
    });
    const run_threads_profile = b.addRunArtifact(threads_profile);
    run_threads_profile.has_side_effects = true;
    const threads_profile_case = b.option([]const u8, "threads-profile-case", "Run one exact threads-profile scenario name");
    const threads_profile_max_workers = b.option(usize, "threads-profile-max-workers", "Cap worker-count rows in threads-profile");
    if (threads_profile_case) |case| {
        run_threads_profile.addArg(case);
    } else if (threads_profile_max_workers != null) {
        run_threads_profile.addArg("");
    }
    if (threads_profile_max_workers) |max_workers| run_threads_profile.addArg(b.fmt("{d}", .{max_workers}));
    const threads_profile_step = b.step("threads-profile", "Profile no-GIL Thread contention, async waits, and .gil fallback cost");
    threads_profile_step.dependOn(&run_threads_profile.step);

    // Internal mid-script parallel-GC telemetry. Kept separate from the broad
    // contention matrix so collector convergence can be profiled in isolation.
    const midgc_profile = b.addExecutable(.{
        .name = "midgc-profile",
        .root_module = b.createModule(.{
            .root_source_file = b.path("bench/midgc.zig"),
            .target = target,
            .optimize = std.builtin.OptimizeMode.fast,
            .imports = &.{.{ .name = "js", .module = bench_js_mod }},
        }),
    });
    const run_midgc_profile = b.addRunArtifact(midgc_profile);
    run_midgc_profile.has_side_effects = true;
    const midgc_profile_step = b.step("midgc-profile", "Profile internal mid-script parallel-GC convergence and pause telemetry");
    midgc_profile_step.dependOn(&run_midgc_profile.step);

    // GC allocation/lifecycle profile: compare arena, explicit-GC, no-GIL
    // threaded GC, and `.gil = true` lifecycle costs. Local performance tool.
    const gc_profile = b.addExecutable(.{
        .name = "gc-profile",
        .root_module = b.createModule(.{
            .root_source_file = b.path("bench/gc.zig"),
            .target = target,
            .optimize = std.builtin.OptimizeMode.fast,
            .imports = &.{.{ .name = "js", .module = bench_js_mod }},
        }),
    });
    const run_gc_profile = b.addRunArtifact(gc_profile);
    run_gc_profile.has_side_effects = true;
    const gc_profile_case = b.option([]const u8, "gc-profile-case", "Run one exact gc-profile table name");
    if (gc_profile_case) |case| run_gc_profile.addArg(case);
    const gc_profile_step = b.step("gc-profile", "Profile GC allocation and Context lifecycle costs");
    gc_profile_step.dependOn(&run_gc_profile.step);

    // Reproducible fragmentation evidence for explicit stop-the-world
    // compaction. The Home TypeScript driver alternates control/compact process order,
    // validates the heap/checksum contract, and optionally preserves raw TSV.
    const gc_compaction_runner = b.addExecutable(.{
        .name = "gc-compaction-benchmark-runner",
        .root_module = b.createModule(.{
            .root_source_file = b.path("bench/gc_compaction.zig"),
            .target = target,
            .optimize = std.builtin.OptimizeMode.fast,
            .link_libc = true,
            .imports = &.{.{ .name = "js", .module = bench_js_mod }},
        }),
    });
    const run_gc_compaction = b.addSystemCommand(&.{ "/usr/bin/env", home_tool, "run", "tools/gc-compaction-benchmark.ts" });
    run_gc_compaction.addArtifactArg(gc_compaction_runner);
    if (b.option(usize, "gc-compaction-benchmark-samples", "GC compaction samples per mode")) |samples|
        run_gc_compaction.addArgs(&.{ "--samples", b.fmt("{d}", .{samples}) });
    if (b.option(bool, "gc-compaction-benchmark-quick", "Run one reduced GC compaction sample") orelse false)
        run_gc_compaction.addArg("--quick");
    if (b.option([]const u8, "gc-compaction-benchmark-raw-out", "Write raw GC compaction samples to this TSV path")) |path|
        run_gc_compaction.addArgs(&.{ "--raw-out", path });
    if (b.option([]const u8, "gc-compaction-benchmark-markdown-out", "Write the GC compaction report to this Markdown path")) |path|
        run_gc_compaction.addArgs(&.{ "--markdown-out", path });
    run_gc_compaction.has_side_effects = true;
    const gc_compaction_step = b.step("gc-compaction-benchmark", "Benchmark retained backing and pause cost after explicit compaction");
    gc_compaction_step.dependOn(&run_gc_compaction.step);

    // Reproducible age/trigger-policy evidence for the generational nursery.
    // The Home TypeScript driver alternates policy order, validates exact checksums and
    // byte conservation, and can preserve the raw TSV plus generated report.
    const gc_generation_runner = b.addExecutable(.{
        .name = "gc-generation-benchmark-runner",
        .root_module = b.createModule(.{
            .root_source_file = b.path("bench/gc_generation.zig"),
            .target = target,
            .optimize = std.builtin.OptimizeMode.fast,
            .link_libc = true,
            .imports = &.{.{ .name = "js", .module = bench_js_mod }},
        }),
    });
    const run_gc_generation = b.addSystemCommand(&.{ "/usr/bin/env", home_tool, "run", "tools/gc-generation-benchmark.ts" });
    run_gc_generation.addArtifactArg(gc_generation_runner);
    if (b.option(usize, "gc-generation-benchmark-samples", "GC generation samples per matrix row")) |samples|
        run_gc_generation.addArgs(&.{ "--samples", b.fmt("{d}", .{samples}) });
    if (b.option(bool, "gc-generation-benchmark-quick", "Run one reduced GC generation matrix") orelse false)
        run_gc_generation.addArg("--quick");
    if (b.option([]const u8, "gc-generation-benchmark-raw-out", "Write raw GC generation samples to this TSV path")) |path|
        run_gc_generation.addArgs(&.{ "--raw-out", path });
    if (b.option([]const u8, "gc-generation-benchmark-markdown-out", "Write the GC generation report to this Markdown path")) |path|
        run_gc_generation.addArgs(&.{ "--markdown-out", path });
    if (b.option(bool, "gc-generation-benchmark-update-readme", "Regenerate the README GC generation headline") orelse false)
        run_gc_generation.addArgs(&.{ "--readme", "README.md" });
    run_gc_generation.has_side_effects = true;
    const gc_generation_step = b.step("gc-generation-benchmark", "Benchmark nursery ages, triggers, pauses, and no-GIL rendezvous");
    gc_generation_step.dependOn(&run_gc_generation.step);

    // Compact standalone JavaScript app runtime & single-file compiler for
    // Stacks desktop/CLI apps (`zig build runtime -Doptimize=ReleaseSmall -Dslim=true`).
    const runtime_options = b.addOptions();
    runtime_options.addOption([]const u8, "version", @import("build.zig.zon").version);
    const app_runtime = b.addExecutable(.{
        .name = "zig-js-runtime",
        .root_module = b.createModule(.{
            .root_source_file = b.path("runtime/main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .sanitize_thread = tsan,
            .strip = if (optimize != .debug) true else null,
            .imports = &.{.{ .name = "js", .module = mod }},
        }),
    });
    app_runtime.root_module.addOptions("runtime_options", runtime_options);
    app_runtime.root_module.linkSystemLibrary("sqlite3", .{});
    const install_app_runtime = b.addInstallArtifact(app_runtime, .{});
    const runtime_step = b.step("runtime", "Build standalone zig-js-runtime executable (use -Doptimize=ReleaseSmall -Dslim=true for ~4.5 MB binary)");
    runtime_step.dependOn(&install_app_runtime.step);
}
