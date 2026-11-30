# Farm sanity checks, adversarial torture tests, the complete antfarm_test.d
# suite (also under TSan), and controlled ordering schedules.
ROOT := ../..
DFLAGS ?= -g -O1
DC ?= ldc2
# Default for the TSan binaries; also baked into __tsan_default_options.
TSAN_OPTIONS ?= history_size=7 halt_on_error=1

INCLUDES := -I$(ROOT) -I.
FARM_DEPS := $(wildcard *.d) $(wildcard $(ROOT)/antfarm/*.d) $(wildcard $(ROOT)/antfarm/actors/*.d)

.PHONY: all sanity torture run run-tsan run-dmd run-t19 clean baseline allwrite run-allwrite \
	farm-unit-build farm-tsan run-farm-tsan check-farm-ordering run-subscription-live-tsan

all: torture_tests t19 sweep_cursor

allwrite: write_protection_allwrite boundary_runoff_allwrite

write_protection_allwrite: $(FARM_DEPS)
	$(DC) $(DFLAGS) -i -d-version=AntfarmWriteAuditHooks $(INCLUDES) write_protection.d -of=$@ -od=.obj-$@

boundary_runoff_allwrite: $(FARM_DEPS)
	$(DC) $(DFLAGS) -i $(INCLUDES) boundary_runoff.d -of=$@ -od=.obj-$@

run-allwrite: allwrite
	./boundary_runoff_allwrite
	./boundary_runoff_allwrite live
	./write_protection_allwrite

torture_tests: $(FARM_DEPS)
	$(DC) $(DFLAGS) -i $(INCLUDES) torture_tests.d -of=$@ -od=.obj-$@

t19: $(FARM_DEPS)
	$(DC) $(DFLAGS) -i $(INCLUDES) t19_flood_lap.d -of=$@ -od=.obj-$@

sweep_cursor: $(FARM_DEPS)
	$(DC) $(DFLAGS) -i -d-version=AntfarmSweepStats $(INCLUDES) sweep_cursor.d -of=$@ -od=.obj-$@

run: torture_tests sweep_cursor check-parallel
	./torture_tests
	./sweep_cursor

torture: torture_tests
	./torture_tests

run-t19: t19
	./t19

run-tsan:
	$(DC) -g -O1 -fsanitize=thread -i -d-version=TSan $(INCLUDES) torture_tests.d -of=torture_tests_tsan -od=.obj-torture-tsan
	TSAN_OPTIONS='$(TSAN_OPTIONS)' ./torture_tests_tsan
	python3 run_parallel.py --tsan

.PHONY: check-parallel check-parallel-dmd
check-parallel:
	python3 run_parallel.py --compiler $(DC)

check-parallel-dmd:
	python3 run_parallel.py --compiler dmd

run-t19-tsan:
	$(DC) -g -O1 -fsanitize=thread -i -d-version=TSan $(INCLUDES) t19_flood_lap.d -of=t19_tsan -od=.obj-t19-tsan
	TSAN_OPTIONS='$(TSAN_OPTIONS)' ./t19_tsan

run-dmd:
	dmd -g -checkaction=context -i $(INCLUDES) torture_tests.d -of=torture_tests_dmd -od=.obj-torture-dmd
	./torture_tests_dmd

run-t19-dmd:
	dmd -g -checkaction=context -i $(INCLUDES) t19_flood_lap.d -of=t19_dmd -od=.obj-t19-dmd
	./t19_dmd

# Keep this build phony: switching DC/DFLAGS must rebuild the unit binary.
farm-unit-build: $(FARM_DEPS)
	$(DC) $(DFLAGS) -i $(INCLUDES) antfarm_test.d -of=antfarm_test_review -od=.obj-unit

# Fast deterministic geometry, membership, Live, reference, and capacity checks.
sanity: farm-unit-build
	./antfarm_test_review sanity

# The complete Farm/actor unit suite (antfarm_test.d), built outside dub.
baseline: farm-unit-build
	./antfarm_test_review

# ThreadSanitizer build of the Farm unit suite (antfarm_test.d). Part of `make check`.
farm-tsan: $(FARM_DEPS)
	ldc2 -fsanitize=thread -d-version=TSan -g -O1 -i $(INCLUDES) antfarm_test.d -of=antfarm_test_tsan -od=.obj-unit-tsan
	ldc2 -fsanitize=thread -d-version=TSan -g -O1 -i $(INCLUDES) leaf_reuse.d -of=antfarm_test_leaf_tsan -od=.obj-leaf-tsan
	ldc2 -fsanitize=thread -d-version=TSan -d-version=AntfarmWriteAuditHooks -g -O1 -i $(INCLUDES) subscription_live.d -of=antfarm_test_subscription_tsan -od=.obj-sub-tsan

run-farm-tsan: farm-tsan
	$(ROOT)/scripts/run-farm-tsan.sh

# Controlled subscription/reclamation schedules; hooks compile out normally.
check-farm-ordering:
	python3 $(ROOT)/scripts/check-ring-stores.py
	ldc2 -g -O1 -i -d-version=AntfarmWriteAuditHooks $(INCLUDES) farm_ordering.d -of=antfarm_test_ordering -od=.obj-ord-ldc
	./antfarm_test_ordering
	dmd -g -i -version=AntfarmWriteAuditHooks $(INCLUDES) farm_ordering.d -of=antfarm_test_ordering_dmd -od=.obj-ord-dmd
	./antfarm_test_ordering_dmd
	ldc2 -g -O1 -i -d-version=AntfarmWriteAuditHooks $(INCLUDES) subscription_live.d -of=antfarm_test_subscription -od=.obj-sub-ldc
	./antfarm_test_subscription
	dmd -g -i -version=AntfarmWriteAuditHooks $(INCLUDES) subscription_live.d -of=antfarm_test_subscription_dmd -od=.obj-sub-dmd
	./antfarm_test_subscription_dmd
	ldc2 -g -O1 -i $(INCLUDES) leaf_reuse.d -of=antfarm_test_leaf -od=.obj-leaf-ldc
	./antfarm_test_leaf
	dmd -g -i $(INCLUDES) leaf_reuse.d -of=antfarm_test_leaf_dmd -od=.obj-leaf-dmd
	./antfarm_test_leaf_dmd

# The Live schedules alone under TSan; run-farm-tsan includes the same run.
run-subscription-live-tsan:
	ldc2 -g -O1 -fsanitize=thread -i -d-version=TSan -d-version=AntfarmWriteAuditHooks $(INCLUDES) subscription_live.d -of=antfarm_test_subscription_tsan -od=.obj-sub-tsan
	TSAN_OPTIONS='$(TSAN_OPTIONS)' ./antfarm_test_subscription_tsan

clean:
	rm -rf torture_tests sweep_cursor torture_tests_tsan torture_tests_dmd t19 t19_tsan t19_dmd write_protection_allwrite boundary_runoff_allwrite *.o .obj-*
	rm -f antfarm_test_review antfarm_test_tsan antfarm_test_leaf_tsan antfarm_test_ordering antfarm_test_ordering_dmd antfarm_test_leaf antfarm_test_leaf_dmd
	rm -f antfarm_test_subscription antfarm_test_subscription_dmd antfarm_test_subscription_tsan
