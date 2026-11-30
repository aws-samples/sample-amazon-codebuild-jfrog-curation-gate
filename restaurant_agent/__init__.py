"""Restaurant Finder Agent: find restaurants, check weather, and get directions.

This is the sample application that the CodeBuild pipeline in this repo builds
through the JFrog Curation gate. The agent itself is ordinary Strands Agents
code; what the sample demonstrates is that every Python package it depends on
(see requirements.txt) is resolved through, and approved by, JFrog Curation
before the container image is pushed.
"""

__version__ = "1.0.0"
