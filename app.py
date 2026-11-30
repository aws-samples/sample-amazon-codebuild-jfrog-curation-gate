"""Restaurant Finder Agent: HTTP API (the container's entry point).

This is the sample application the pipeline builds. The point of the sample is
the CI/CD Curation gate; the app is a realistic Strands Agents service whose
dependency tree (see requirements.txt) gives Curation something real to check.

Run locally (after `pip install -r requirements.txt`):
    python app.py                       # listens on 0.0.0.0:8080
    APP_HOST=127.0.0.1 python app.py    # loopback only

Run the container image (see README for building it):
    docker run --rm -p 127.0.0.1:8080:8080 \\
      -e AWS_REGION -e AWS_ACCESS_KEY_ID -e AWS_SECRET_ACCESS_KEY -e AWS_SESSION_TOKEN \\
      curated-sample:local

Endpoints:
    GET  /                 Service info
    GET  /health           Health check (no AWS access needed)
    POST /restaurants      Direct restaurant search, no LLM
                           body: {"city": "Barcelona", "cuisine": "sushi", "limit": 5}
    GET  /weather/{city}   Direct weather lookup, no LLM
    POST /directions       Directions, no LLM
                           query: ?from_place=Barcelona&to_place=Sitges
    POST /chat             Ask the agent (needs Amazon Bedrock access)
                           body: {"message": "Find sushi in Barcelona and check the weather"}

Example:
    curl -s localhost:8080/health
    curl -s -X POST localhost:8080/restaurants \\
      -H 'content-type: application/json' -d '{"city":"Barcelona","cuisine":"sushi"}'
    curl -s -X POST localhost:8080/chat \\
      -H 'content-type: application/json' \\
      -d '{"message":"Find me a sushi place in Barcelona and tell me the weather"}'

/chat calls Amazon Bedrock, so the process needs AWS credentials and model
access; see restaurant_agent/agent.py for BEDROCK_MODEL_ID and AWS_REGION.
The direct endpoints only call the public APIs listed in restaurant_agent/tools.py.

This sample has no authentication. Do not expose it beyond your machine or a
private network without putting authentication in front of it.
"""

import logging
import os

from fastapi import FastAPI, HTTPException
from pydantic import BaseModel, Field

from restaurant_agent import __version__
from restaurant_agent.agent import create_agent
from restaurant_agent.tools import find_restaurants, get_directions, get_weather

logger = logging.getLogger(__name__)

app = FastAPI(
    title="Restaurant Finder Agent API",
    description="Sample Strands Agents service built through a JFrog Curation gate",
    version=__version__,
)

# One agent instance, created on first use so /health works without AWS access.
_agent = None


def get_agent():
    """Lazy-initialize the agent."""
    global _agent
    if _agent is None:
        _agent = create_agent()
    return _agent


# --- Request/response models -------------------------------------------------


class ChatRequest(BaseModel):
    message: str = Field(..., min_length=1, max_length=2000, description="User message to the agent")


class ChatResponse(BaseModel):
    response: str = Field(..., description="Agent response")


class RestaurantSearchRequest(BaseModel):
    city: str = Field(..., min_length=1, max_length=100, description="City to search in")
    cuisine: str = Field(..., min_length=1, max_length=40, description="Type of cuisine")
    limit: int = Field(default=5, ge=1, le=20, description="Max results")


# --- Endpoints ---------------------------------------------------------------


@app.get("/")
def root():
    return {
        "service": "restaurant-finder",
        "version": __version__,
        "message": "Built through a JFrog Curation gate.",
    }


@app.get("/health")
def health_check():
    return {"status": "healthy", "agent": "restaurant-finder", "version": __version__}


@app.post("/chat", response_model=ChatResponse)
def chat(request: ChatRequest):
    """Send a message to the restaurant finder agent (calls Amazon Bedrock)."""
    try:
        result = get_agent()(request.message)
    except Exception:
        logger.exception("Agent invocation failed")
        raise HTTPException(status_code=502, detail="Agent error; see server logs.")
    return ChatResponse(response=str(result))


@app.post("/restaurants")
def search_restaurants(request: RestaurantSearchRequest):
    """Direct restaurant search without the agent."""
    return find_restaurants(city=request.city, cuisine=request.cuisine, limit=request.limit)


@app.get("/weather/{city}")
def weather(city: str):
    """Direct weather lookup without the agent."""
    return get_weather(city=city)


@app.post("/directions")
def directions(from_place: str, to_place: str):
    """Directions between two places without the agent."""
    return get_directions(from_place=from_place, to_place=to_place)


if __name__ == "__main__":
    import uvicorn

    logging.basicConfig(level=logging.INFO)

    # Bind address is configurable via APP_HOST. The default is 0.0.0.0 because
    # this runs as a containerized service: the process must listen on all
    # interfaces inside the container for the published port to be reachable.
    # Isolation is provided by the container/network boundary, not by binding
    # to loopback. Override APP_HOST (e.g. 127.0.0.1) for a local-only bind.
    host = os.getenv("APP_HOST", "0.0.0.0")  # nosec B104
    port = int(os.getenv("APP_PORT", "8080"))
    uvicorn.run(app, host=host, port=port)
