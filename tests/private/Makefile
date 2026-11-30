ROOT := ../..
DC ?= ldc2
DFLAGS ?= -g -O1
DEPS := $(wildcard *.d) $(ROOT)/antfarm/package.d $(ROOT)/antfarm/allocation.d $(ROOT)/antfarm/actors/actor.d $(ROOT)/antfarm/actors/wave.d $(ROOT)/antfarm/actors/private_actor.d
INCLUDES := -I$(ROOT) -I.
.PHONY: doc-example death run run-dmd run-tsan run-death run-death-dmd clean
private_tests: $(DEPS) Makefile
	$(DC) $(DFLAGS) -i -d-version=AntfarmWriteAuditHooks -d-version=AntfarmActorTestHooks $(INCLUDES) main.d -of=$@ -od=.obj-$@
private_tests_dmd: $(DEPS) Makefile
	dmd -g -i -version=AntfarmWriteAuditHooks -version=AntfarmActorTestHooks $(INCLUDES) main.d -of=$@ -od=.obj-$@
run: private_tests
	ANTFARM_HUGE_PAGES=0 ./private_tests
run-dmd: private_tests_dmd
	ANTFARM_HUGE_PAGES=0 ./private_tests_dmd
private_tests_tsan: $(DEPS) Makefile
	ldc2 -g -O1 -fsanitize=thread -i -d-version=TSan -d-version=AntfarmWriteAuditHooks -d-version=AntfarmActorTestHooks $(INCLUDES) main.d -of=private_tests_tsan -od=.obj-$@
run-tsan: private_tests_tsan
	ANTFARM_HUGE_PAGES=0 TSAN_OPTIONS=history_size=7:halt_on_error=1 ./private_tests_tsan

# Fatal-death harness, built in both debug and -release so the checks cannot
# hide behind asserts (which -release removes). `death` re-execs
# /proc/self/exe, requires a nonzero death and the exact "antfarm fatal:"
# stderr text; `death-negative-control` proves the harness rejects a
# zero-exit survivor and a nonzero death with the wrong stderr text.
private_tests_release: $(DEPS) Makefile
	$(DC) $(DFLAGS) -release -i -d-version=AntfarmWriteAuditHooks -d-version=AntfarmActorTestHooks $(INCLUDES) main.d -of=$@ -od=.obj-$@
private_tests_dmd_release: $(DEPS) Makefile
	dmd -g -release -i -version=AntfarmWriteAuditHooks -version=AntfarmActorTestHooks $(INCLUDES) main.d -of=$@ -od=.obj-$@
death: run-death run-death-dmd

run-death: private_tests private_tests_release
	ANTFARM_HUGE_PAGES=0 ./private_tests death
	ANTFARM_HUGE_PAGES=0 ./private_tests death-negative-control
	ANTFARM_HUGE_PAGES=0 ./private_tests_release death
	ANTFARM_HUGE_PAGES=0 ./private_tests_release death-negative-control
run-death-dmd: private_tests_dmd private_tests_dmd_release
	ANTFARM_HUGE_PAGES=0 ./private_tests_dmd death
	ANTFARM_HUGE_PAGES=0 ./private_tests_dmd death-negative-control
	ANTFARM_HUGE_PAGES=0 ./private_tests_dmd_release death
	ANTFARM_HUGE_PAGES=0 ./private_tests_dmd_release death-negative-control

clean:
	rm -rf private_tests private_tests_release private_tests_dmd \
		private_tests_dmd_release private_tests_tsan *.o .obj-*

doc-example:
	python3 extract_doc_examples.py
	for source in .doc-examples/*.d; do \
		for compiler in ldc2 dmd; do \
			for flags in -g -release; do \
				$$compiler $$flags -i -I$(ROOT) $$source -of=.doc-examples/example -od=.doc-examples/obj || exit $$?; \
				ANTFARM_HUGE_PAGES=0 ./.doc-examples/example || exit $$?; \
			done; \
		done; \
	done
