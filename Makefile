.PHONY: help install dev-install test lint format clean run-dashboard

help:
	@echo "Bonito - AI race engineer for F1 25"
	@echo "Available commands:"
	@echo "  make install       Install dependencies"
	@echo "  make dev-install   Install with dev dependencies"
	@echo "  make test          Run tests with coverage"
	@echo "  make lint          Run linting checks"
	@echo "  make format        Auto-format code"
	@echo "  make clean         Remove build artifacts"
	@echo "  make run-dashboard Start the dashboard server"

install:
	pip install -e .

dev-install:
	pip install -e ".[dev,dashboard]"

test:
	pytest

lint:
	ruff check src/ tests/
	mypy src/

format:
	black src/ tests/
	ruff check --fix src/ tests/

clean:
	find . -type d -name __pycache__ -exec rm -rf {} +
	find . -type d -name .pytest_cache -exec rm -rf {} +
	find . -type d -name .mypy_cache -exec rm -rf {} +
	find . -type d -name .ruff_cache -exec rm -rf {} +
	find . -type d -name *.egg-info -exec rm -rf {} +
	find . -type d -name build -exec rm -rf {} +
	find . -type d -name dist -exec rm -rf {} +

run-dashboard:
	python -m uvicorn bonito.dashboard.app:app --host 0.0.0.0 --port 8000 --reload
