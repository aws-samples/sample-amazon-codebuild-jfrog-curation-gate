"""Restaurant Finder Agent: interactive command-line chat.

Talk to the same agent that app.py serves over HTTP, from your terminal.

Usage (after `pip install -r requirements.txt`):
    python main.py
    python main.py --model us.anthropic.claude-sonnet-4-20250514-v1:0

Try:
    Find me a good sushi place in Barcelona and tell me the weather there
    How do I get from Barcelona to Sitges?
    What is "pa amb tomàquet" in English?

Needs AWS credentials with Amazon Bedrock access for the chosen model
(AWS_REGION defaults to us-east-1). Type 'quit' or 'exit' to stop.
"""

import argparse

from restaurant_agent.agent import create_agent


def main():
    parser = argparse.ArgumentParser(description="Restaurant Finder Agent")
    parser.add_argument(
        "--model",
        default=None,
        help="Bedrock model ID (default: BEDROCK_MODEL_ID or Claude Sonnet 4)",
    )
    args = parser.parse_args()

    print("Restaurant Finder Agent")
    print("=" * 40)
    print("Ask me to find restaurants, check weather,")
    print("get directions, or translate menu items.")
    print("Type 'quit' or 'exit' to stop.\n")

    agent = create_agent(model_id=args.model)

    while True:
        try:
            user_input = input("\nYou: ").strip()
        except (KeyboardInterrupt, EOFError):
            print("\n\nGoodbye!")
            break

        if not user_input:
            continue
        if user_input.lower() in ("quit", "exit", "q"):
            print("\nGoodbye!")
            break

        # The agent streams its answer to stdout as it generates it.
        print("\nAgent: ", end="", flush=True)
        agent(user_input)
        print()


if __name__ == "__main__":
    main()
