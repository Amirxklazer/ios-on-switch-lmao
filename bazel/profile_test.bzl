"""Analysis tests of SWITCH_DEBUG, SWITCH_METAL_PROBES, and optimization/LTO flags on user-space compiles."""

load("@bazel_skylib//lib:unittest.bzl", "analysistest", "asserts")
load("//gpu:defs.bzl", "metal_plugin")
load("//kernel/rules:package.bzl", "ios_binary")

def _expect(env, mnemonic, wanted, expected_flags = [], forbidden_flags = [], expected_probes = None):
    actions = [a for a in analysistest.target_actions(env) if a.mnemonic == mnemonic]
    asserts.true(env, len(actions) > 0, "no {} action".format(mnemonic))
    for action in actions:
        found = [a for a in action.argv if a.startswith("-DSWITCH_DEBUG")]
        asserts.equals(env, [wanted], found, "{}'s SWITCH_DEBUG".format(mnemonic))
        if expected_probes != None:
            probes = [a for a in action.argv if a.startswith("-DSWITCH_METAL_PROBES")]
            asserts.equals(env, [expected_probes], probes, "{}'s SWITCH_METAL_PROBES".format(mnemonic))
        for flag in expected_flags:
            asserts.true(env, flag in action.argv, "{} missing {}".format(mnemonic, flag))
        for flag in forbidden_flags:
            asserts.false(env, flag in action.argv, "{} has forbidden {}".format(mnemonic, flag))

def _make(
        mnemonic,
        profile,
        wanted,
        diagnostics = True,
        metal_probes = False,
        expected_flags = [],
        forbidden_flags = [],
        expected_probes = None,
        link_flags = []):
    def impl(ctx):
        env = analysistest.begin(ctx)
        _expect(env, mnemonic, wanted, expected_flags, forbidden_flags, expected_probes)
        if link_flags:
            links = [a for a in analysistest.target_actions(env) if a.mnemonic == "MetalPluginLink"]
            asserts.equals(env, 1, len(links), "one MetalPluginLink action")
            for flag in link_flags:
                asserts.true(env, flag in links[0].argv, "MetalPluginLink missing {}".format(flag))
        return analysistest.end(env)

    settings = {
        str(Label("//bazel:profile")): profile,
        str(Label("//bazel:diagnostics")): diagnostics,
        str(Label("//gpu:metal_probes")): metal_probes,
    }
    return analysistest.make(impl, config_settings = settings)

_PLUGIN_OPT_FLAGS = ["-O3", "-fno-math-errno", "-fno-trapping-math", "-flto=thin"]
_PLUGIN_FORBIDDEN_FLAGS = ["-O2", "-ffast-math", "-ffinite-math-only"]
_PLUGIN_LINK_FLAGS = ["-O3", "-flto=thin"]

_ios_debug_test = _make("IosBinary", "debug", "-DSWITCH_DEBUG=1", expected_flags = ["-flto=thin"])
_ios_release_test = _make("IosBinary", "release", "-DSWITCH_DEBUG=0", expected_flags = ["-flto", "-DNDEBUG"])
_ios_no_diagnostics_test = _make("IosBinary", "debug", "-DSWITCH_DEBUG=0", diagnostics = False, expected_flags = ["-flto=thin"])
_plugin_debug_test = _make(
    "ObjcxxCompile",
    "debug",
    "-DSWITCH_DEBUG=1",
    expected_flags = _PLUGIN_OPT_FLAGS,
    forbidden_flags = _PLUGIN_FORBIDDEN_FLAGS,
    expected_probes = "-DSWITCH_METAL_PROBES=0",
    link_flags = _PLUGIN_LINK_FLAGS,
)
_plugin_debug_probes_test = _make(
    "ObjcxxCompile",
    "debug",
    "-DSWITCH_DEBUG=1",
    metal_probes = True,
    expected_flags = _PLUGIN_OPT_FLAGS,
    forbidden_flags = _PLUGIN_FORBIDDEN_FLAGS,
    expected_probes = "-DSWITCH_METAL_PROBES=1",
)
_plugin_release_test = _make(
    "ObjcxxCompile",
    "release",
    "-DSWITCH_DEBUG=0",
    metal_probes = True,
    expected_flags = _PLUGIN_OPT_FLAGS + ["-DNDEBUG"],
    forbidden_flags = _PLUGIN_FORBIDDEN_FLAGS,
    expected_probes = "-DSWITCH_METAL_PROBES=0",
    link_flags = _PLUGIN_LINK_FLAGS,
)
_plugin_no_diagnostics_test = _make(
    "ObjcxxCompile",
    "debug",
    "-DSWITCH_DEBUG=0",
    diagnostics = False,
    metal_probes = True,
    expected_flags = _PLUGIN_OPT_FLAGS,
    forbidden_flags = _PLUGIN_FORBIDDEN_FLAGS,
    expected_probes = "-DSWITCH_METAL_PROBES=0",
)

def profile_tests(name, source, objcxx_source):
    """The tests, as one test_suite.

    Args:
        name: the test_suite's name.
        source: any C source (only analysed, never compiled).
        objcxx_source: any .mm source (only analysed, never compiled).
    """
    ios_binary(
        name = name + "_ios_binary",
        srcs = [source],
        out = name + "/ios_binary",
        tags = ["manual"],
    )
    native.genrule(
        name = name + "_stub",
        outs = [name + "/stub.a"],
        cmd = ": > $@",
        tags = ["manual"],
    )
    metal_plugin(
        name = name + "_plugin",
        srcs = [objcxx_source],
        compile = ":" + name + "_stub",
        tags = ["manual"],
        translate = ":" + name + "_stub",
    )
    tests = {
        "_ios_binary_debug": (_ios_debug_test, "_ios_binary"),
        "_ios_binary_release": (_ios_release_test, "_ios_binary"),
        "_ios_binary_no_diagnostics": (_ios_no_diagnostics_test, "_ios_binary"),
        "_plugin_debug": (_plugin_debug_test, "_plugin"),
        "_plugin_debug_probes": (_plugin_debug_probes_test, "_plugin"),
        "_plugin_release": (_plugin_release_test, "_plugin"),
        "_plugin_no_diagnostics": (_plugin_no_diagnostics_test, "_plugin"),
    }
    for suffix, (test, target) in tests.items():
        test(name = name + suffix, target_under_test = ":" + name + target)
    native.test_suite(
        name = name,
        tests = [name + suffix for suffix in tests],
    )
