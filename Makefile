# parametricStudy developer targets.   make help
PY      ?= .venv/bin/python
PIP     ?= .venv/bin/pip
RUFF    ?= .venv/bin/ruff
PYTEST  ?= .venv/bin/pytest

.PHONY: help venv fmt lint test docs check remote-test examples clean

help:
	@echo "venv         create .venv and install requirements-dev.txt"
	@echo "fmt          format with ruff"
	@echo "lint         ruff check + format check"
	@echo "test         pytest with coverage (fake ssh nodes on this PC)"
	@echo "docs         doxygen -> docs/doxygen/html (fails on warnings)"
	@echo "examples     run every testCase/examples/*/run.sh"
	@echo "remote-test  real ssh node:  make remote-test NODE=pascal TEMP=/path/on/node [ENVSCRIPT=/path]"
	@echo "check        lint + test + docs  (run before every commit)"

venv:
	python3 -m venv .venv
	$(PIP) install -q -r requirements-dev.txt

fmt:
	$(RUFF) check --fix parametricStudy tests
	$(RUFF) format parametricStudy tests

lint:
	$(RUFF) check parametricStudy tests
	$(RUFF) format --check parametricStudy tests

test:
	$(PYTEST) -n auto --dist loadfile -m "not serial" --cov=parametricStudy --cov-report=term-missing:skip-covered
	$(PYTEST) -m serial --no-cov   # tests that watch the real load of this PC run alone

docs:
	mkdir -p docs && doxygen Doxyfile
	@test ! -s docs/doxygen-warnings.log || (cat docs/doxygen-warnings.log; exit 1)

examples:
	@for d in testCase/examples/*/; do echo "== $$d"; bash $$d/run.sh || exit 1; done

remote-test:
	PARAMETRICSTUDY_REMOTE_NODE=$(NODE) PARAMETRICSTUDY_REMOTE_TEMP=$(TEMP) PARAMETRICSTUDY_REMOTE_ENV=$(ENVSCRIPT) $(PYTEST) -m remote -k real_node

check: lint test docs

clean:
	rm -rf .pytest_cache .ruff_cache htmlcov .coverage docs/doxygen docs/doxygen-warnings.log
