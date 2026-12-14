"""Pytest configuration and fixtures."""

import pytest


@pytest.fixture
def sample_telemetry_data():
    """Provide sample telemetry data for testing."""
    return {
        "frame_data": {"frame_identifier": 0},
        "motion_data": [],
        "session_data": {},
    }
