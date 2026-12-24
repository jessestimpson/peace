.PHONY: all compile dialyzer test mutations dst dst-serial trace porcupine jepsen tlc tlc-long tlc-soak ind check bench

all: compile

compile:
	rebar3 compile

# Unit and integration tests. They run on real processes and the real clock.
# The second command tests the key-value state machine in bench/.
test:
	rebar3 eunit
	rebar3 as bench eunit

# Shows that the unit tests that an entry of VERIFIED.md names can fail. See
# test/mutations.sh.
mutations:
	test/mutations.sh

# Deterministic simulation with eta. See dst/peace_dst.erl.
#
# The run uses one scheduler thread. A simulated run executes one process at
# a time, so additional threads only contend for that one process.
# Measurements on a ten-core machine:
#   - On an idle machine, one thread is a little faster than the default
#     number of threads and uses a sixth of the CPU.
#   - On a busy machine (for example, while TLC is running), the default is
#     over twenty times slower than the default on an idle machine.
#   - On a busy machine, one thread is about three times slower than one
#     thread on an idle machine.
#
# `dst' runs each test in an Erlang node of its own, and several nodes at
# the same time. See dst/run.sh. `dst-serial' runs the tests one after
# another in one node.
dst:
	dst/run.sh

dst-serial:
	ERL_FLAGS="+S 1" rebar3 as dst eunit

# Trace validation. This target performs simulated runs. TLC checks that each
# run is a behaviour of formal/FlexiblePaxos.tla. See dst/peace_dst_trace.erl.
# Several tests run at the same time. See dst/run.sh. This target needs eta
# and Java.
trace:
	dst/run.sh -t

# Linearizability checking with Porcupine. This target performs simulated
# runs and checks the client history of each run with Porcupine. See
# dst/peace_dst_porcupine_tests.erl. This target needs eta and Go.
porcupine:
	ERL_FLAGS="+S 1" rebar3 as dst eunit --module=peace_dst_porcupine_tests

# The Jepsen test. See jepsen/README.md. This target needs Docker and the
# containers that jepsen/up.sh starts.
jepsen:
	jepsen/run.sh

# Model checking with TLC. See formal/README.md. A config is skipped if its
# model has not changed since the config was last checked. FORCE=1 runs the
# config anyway.
tlc:
	formal/check_all.sh quick

tlc-long:
	formal/check_all.sh long

tlc-soak:
	formal/check_all.sh soak

# Checks the inductive invariant of formal/FlexiblePaxosInd.tla. This target
# needs Apalache.
ind:
	formal/check_ind.sh all

# Benchmarks. The servers run on separate Erlang nodes on this machine. See
# bench/README.md. The target takes about 20 minutes.
bench:
	bench/run.sh all

# `compile' builds without TEST, as a release does. The keys that plant bugs
# are compiled out in that build, and a clause that only a planted bug
# reaches is then an error. `dialyzer' checks the default profile and the
# simulation profile.
dialyzer:
	rebar3 dialyzer
	rebar3 as dst dialyzer

check: compile dialyzer test dst trace tlc
