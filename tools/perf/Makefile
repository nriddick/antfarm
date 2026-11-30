# Synthetic payload throughput, actor, fork-join, ring, and fiber benchmarks.
# Release flags on purpose: this is a perf tool, not a correctness suite.
ROOT := ../..
DC ?= ldc2
DFLAGS ?= -O2 -release
INCLUDES := -I$(ROOT) -I$(ROOT)/threadpool/source -I$(ROOT)/ant_fibers/source \
	-I$(ROOT)/forkjoin/source -I.
FARM_SOURCES := $(ROOT)/antfarm/package.d $(ROOT)/antfarm/allocation.d \
	$(ROOT)/antfarm/ring.d $(ROOT)/antfarm/parallel.d $(ROOT)/antfarm/templates.d
ACTOR_SOURCES := $(ROOT)/antfarm/actors/package.d $(ROOT)/antfarm/actors/actor.d \
	$(ROOT)/antfarm/actors/wave.d $(ROOT)/antfarm/actors/private_actor.d $(ROOT)/antfarm/actors/mimalloc.d
FIBER_SOURCES := $(wildcard $(ROOT)/ant_fibers/source/ant_fibers/*.d)
FORKJOIN_SOURCES := $(wildcard $(ROOT)/forkjoin/source/forkjoin/*.d)
THREADPOOL_SOURCES := $(wildcard $(ROOT)/threadpool/source/threadpool/*.d) \
	$(wildcard $(ROOT)/threadpool/source/threadpool/sys/*.d)
COMMON_PERF := perf_common.d payload_common.d placement.d
MIMALLOC_LIBRARY := $(ROOT)/tests/actors/.build/mimalloc-v3.7.0/libmimalloc.a
MIMALLOC_VERSION ?= -d-version=AntfarmMimallocV3
MIMALLOC_SYSTEM_LIBS ?= -L-lpthread -L-lrt -L-latomic
FAST_PERF_ARGS ?=

SIMPLE_BINS := throughput dual tail actor_ready actor_churn scaling offccd c2c \
	slot_ring parallel subscribe_cost forkjoin_bench

.PHONY: all fast run run-once run-once-constant-header run-once-constant-callandlength \
	dual-run dual-grid-run dual-run-constant-header dual-run-constant-callandlength \
	tail-run grid-run run-grid run-huge run-once-huge dual-run-huge tail-run-huge \
	offccd-plan offccd-smoke check-benchmarks check-tail check-throughput check-dual clean

all: throughput dual tail actor_ready actor_churn scaling offccd c2c forkjoin_bench fiber_mt

fast:
	python3 -B fast_perf.py --build $(FAST_PERF_ARGS)

check-benchmarks: check-tail check-throughput check-dual

check-tail check-throughput check-dual: check-%:
	$(DC) -g -unittest -i -I$(ROOT) -I$(ROOT)/threadpool/source -I. -od=.obj-$*_tests $*.d -of=$*_tests
	./$*_tests --DRT-testmode=test-only

$(SIMPLE_BINS): %: %.d $(COMMON_PERF) $(FARM_SOURCES) $(ACTOR_SOURCES) $(FIBER_SOURCES) $(FORKJOIN_SOURCES) $(THREADPOOL_SOURCES)
	$(DC) $(DFLAGS) -i $(INCLUDES) -od=.obj-$@ -of=$@ $<

fiber_mt: ant_fibers/benchmark_mt.d ant_fibers/bench_common.d $(FARM_SOURCES) $(FIBER_SOURCES) $(THREADPOOL_SOURCES)
	$(DC) $(DFLAGS) -i $(INCLUDES) -Iant_fibers -od=.obj-$@ -of=$@ ant_fibers/benchmark_mt.d ant_fibers/bench_common.d

$(MIMALLOC_LIBRARY): $(ROOT)/third_party/mimalloc/CMakeLists.txt
	$(MAKE) -C $(ROOT)/tests/actors .build/mimalloc-v3.7.0/libmimalloc.a

actor_churn_mimalloc: actor_churn.d $(FARM_SOURCES) $(ACTOR_SOURCES) $(THREADPOOL_SOURCES) $(MIMALLOC_LIBRARY)
	$(DC) $(DFLAGS) $(MIMALLOC_VERSION) -i $(INCLUDES) -od=.obj-$@ -of=$@ actor_churn.d \
		$(MIMALLOC_LIBRARY) $(MIMALLOC_SYSTEM_LIBS)

# The pinned libuv (scripts/build-libuv.py); UV_PREFIX names another
# installation. Not part of `all`.
UV_PREFIX ?= $(ROOT)/.build/libuv/pinned
UV_LIBRARY := $(UV_PREFIX)/lib/libuv.a
UV_LIBS ?= $(UV_LIBRARY) -L-ldl
$(UV_LIBRARY):
	python3 $(ROOT)/scripts/build-libuv.py

uv_latency: uv_latency.d $(ROOT)/antfarm/ring.d $(wildcard $(ROOT)/ant_uv/source/ant_uv/*.d) $(FIBER_SOURCES) $(THREADPOOL_SOURCES) $(UV_LIBRARY)
	$(DC) $(DFLAGS) -i $(INCLUDES) -I$(ROOT)/ant_uv/source \
		uv_latency.d $(UV_LIBS) -of=$@ -od=.obj-$@

# Needs the pinned libuv, SDL 3.2+ and the pinned mimalloc; not part of `all`.
SDL3_LIBS ?= -L-lSDL3
file_loading: file_loading.d $(ROOT)/antfarm/ring.d $(wildcard $(ROOT)/ant_uv/source/ant_uv/*.d) $(FIBER_SOURCES) $(THREADPOOL_SOURCES) $(MIMALLOC_LIBRARY) $(UV_LIBRARY)
	$(DC) $(DFLAGS) $(MIMALLOC_VERSION) -i $(INCLUDES) -I$(ROOT)/ant_uv/source \
		file_loading.d $(MIMALLOC_LIBRARY) $(MIMALLOC_SYSTEM_LIBS) $(UV_LIBS) $(SDL3_LIBS) \
		-of=$@ -od=.obj-$@

run: throughput
	./throughput

run-once: throughput
	./throughput --once

run-once-constant-header: throughput
	./throughput --once --constant-header

run-once-constant-callandlength: throughput
	./throughput --once --constant-callandlength

grid-run: throughput
	./throughput --grid 8

run-grid: grid-run

dual-run: dual
	./dual

dual-grid-run: dual
	./dual --grid 8

dual-run-constant-header: dual
	./dual --constant-header

dual-run-constant-callandlength: dual
	./dual --constant-callandlength

tail-run: tail
	./tail | tee last_tail.txt

run-huge: throughput
	./throughput --huge

run-once-huge: throughput
	./throughput --once --huge

dual-run-huge: dual
	./dual --huge

tail-run-huge: tail
	./tail --huge | tee last_tail_huge.txt

offccd-plan: offccd
	./offccd --plan-only --off-c 8

offccd-smoke: offccd c2c
	python3 -B offccd_sweep.py --suite smoke --out /tmp/offccd-smoke-$$$$

clean:
	rm -f $(SIMPLE_BINS) actor_churn_mimalloc fiber_mt uv_latency file_loading \
		tail_tests throughput_tests dual_tests *.o
	rm -rf .obj-*
