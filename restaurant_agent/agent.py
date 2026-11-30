"""Restaurant Finder Agent using the Strands Agents SDK.

The agent helps users find restaurants, check the weather for outdoor dining,
get directions, and translate menu items. The tools use free public APIs (see
tools.py); the language model is served by Amazon Bedrock.

Configuration (environment variables):
    BEDROCK_MODEL_ID  Bedrock model or inference profile ID
                      (default: us.anthropic.claude-sonnet-4-20250514-v1:0)
    AWS_REGION        Region for Bedrock (default: us-east-1)

The caller needs AWS credentials with bedrock:InvokeModel (and
bedrock:InvokeModelWithResponseStream) for that model, and model access
enabled in the Bedrock console.
"""

import os

from strands import Agent
from strands.models.bedrock import BedrockModel

from restaurant_agent.tools import (
    find_restaurants,
    get_directions,
    get_weather,
    translate_menu_item,
)

DEFAULT_MODEL_ID = "us.anthropic.claude-sonnet-4-20250514-v1:0"

SYSTEM_PROMPT = """You are a helpful restaurant finder assistant. You help users discover
restaurants, check weather for outdoor dining, get directions, and translate menu items.

When a user asks for restaurant recommendations:
1. Use find_restaurants to search for places matching their criteria
2. Present results clearly with name, address, distance, and opening hours
3. If they mention outdoor dining or weather concerns, proactively check the weather
4. Offer to provide directions if they pick a restaurant

When presenting restaurants:
- Format results in a clear, readable way
- Highlight key info: name, cuisine, distance, opening hours
- If a restaurant has a website or phone, include it
- Suggest checking weather if outdoor dining might be relevant

IMPORTANT: If a tool returns an error, do NOT retry it. Report the error to the user and
offer to help in other ways using your knowledge.

Be conversational, helpful, and proactive. If a user asks about a city you can search,
do the search right away rather than asking for confirmation.
"""


def create_agent(model_id: str | None = None) -> Agent:
    """Create and return the Restaurant Finder Agent.

    Args:
        model_id: Bedrock model ID. Defaults to BEDROCK_MODEL_ID, then
            DEFAULT_MODEL_ID.

    Returns:
        A configured Strands Agent instance.
    """
    model = BedrockModel(
        model_id=model_id or os.getenv("BEDROCK_MODEL_ID", DEFAULT_MODEL_ID),
        region_name=os.getenv("AWS_REGION", "us-east-1"),
    )

    return Agent(
        model=model,
        system_prompt=SYSTEM_PROMPT,
        tools=[find_restaurants, get_weather, get_directions, translate_menu_item],
    )
