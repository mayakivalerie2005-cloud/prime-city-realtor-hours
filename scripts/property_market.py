
import os
import json
import random
from pathlib import Path
from datetime import datetime, timezone, timedelta
from urllib.parse import urlsplit, urlunsplit, parse_qsl, urlencode

import requests

# ============================================================
# PRIME CITY - PROPERTY MARKET CONFIGURATION
# ============================================================

ROOT = Path(__file__).resolve().parent.parent

STATE_FILE = ROOT / "data" / "market_state.json"
IMAGE_FILE = ROOT / "assets" / "prime-city-district-map.png"

IMAGE_NAME = "prime-city-district-map.png"

WEBHOOK = os.getenv("PROPERTY_MARKET_DISCORD_WEBHOOK_URL")

# New district starting prices
BASE_PRICES = {
    "District 1": 5_000_000,
    "District 2": 6_000_000,
    "District 3": 7_000_000,
    "District 4": 8_000_000,
    "District 5": 9_500_000,
    "District 6": 14_000_000,
}

# Maximum price increase above each district's base price
MAX_INCREASE = 1_000_000

# Maximum random movement per week
MAX_WEEKLY_MOVEMENT = 200_000

# Prices move in increments of $10,000
STEP = 10_000

# Market update schedule: Monday at 08:00 UTC
MARKET_UPDATE_HOUR = 8

# Discord request timeout
REQUEST_TIMEOUT = 30

# ============================================================
# PRICE BOUNDARIES
# ============================================================

def get_min_price(district):
    return BASE_PRICES[district]

def get_max_price(district):
    return BASE_PRICES[district] + MAX_INCREASE

def clamp_price(district, price):
    return max(
        get_min_price(district),
        min(get_max_price(district), price)
    )

# ============================================================
# MARKET STATE
# ============================================================

def save_state(state):
    STATE_FILE.parent.mkdir(parents=True, exist_ok=True)

    temporary_file = STATE_FILE.with_suffix(".tmp")

    with open(temporary_file, "w", encoding="utf-8") as file:
        json.dump(state, file, indent=4)

    temporary_file.replace(STATE_FILE)

def load_state():
    if not STATE_FILE.exists():
        return {
            "current_prices": BASE_PRICES.copy(),
            "previous_prices": BASE_PRICES.copy(),
            "updated_at": int(datetime.now(timezone.utc).timestamp()),
            "week_key": None,
            "message_id": None,
        }

    with open(STATE_FILE, "r", encoding="utf-8") as file:
        state = json.load(file)

    state.setdefault("current_prices", BASE_PRICES.copy())
    state.setdefault("previous_prices", BASE_PRICES.copy())
    state.setdefault("updated_at", int(datetime.now(timezone.utc).timestamp()))
    state.setdefault("week_key", None)
    state.setdefault("message_id", None)

    repair_prices(state)

    return state

def repair_prices(state):
    """
    Ensure all saved prices respect the new district
    starting prices and maximum price boundaries.
    """

    for district in BASE_PRICES:

        current = state["current_prices"].get(
            district,
            BASE_PRICES[district]
        )

        previous = state["previous_prices"].get(
            district,
            BASE_PRICES[district]
        )

        state["current_prices"][district] = clamp_price(
            district,
            current
        )

        state["previous_prices"][district] = clamp_price(
            district,
            previous
        )

# ============================================================
# MARKET WEEK CALCULATION
# ============================================================

def get_market_week_key(now=None):
    """
    Market week begins every Monday at 08:00 UTC.
    """

    if now is None:
        now = datetime.now(timezone.utc)

    now = now.astimezone(timezone.utc)

    monday = now - timedelta(days=now.weekday())

    market_start = monday.replace(
        hour=MARKET_UPDATE_HOUR,
        minute=0,
        second=0,
        microsecond=0
    )

    if now < market_start:
        market_start -= timedelta(days=7)

    return market_start.strftime("%Y-%m-%d")

def get_next_update():
    """
    Return the next Monday at 08:00 UTC.
    """

    now = datetime.now(timezone.utc)

    days_until_monday = (7 - now.weekday()) % 7

    next_update = (
        now + timedelta(days=days_until_monday)
    ).replace(
        hour=MARKET_UPDATE_HOUR,
        minute=0,
        second=0,
        microsecond=0
    )

    if next_update <= now:
        next_update += timedelta(days=7)

    return int(next_update.timestamp())

# ============================================================
# WEEKLY PRICE FLUCTUATIONS
# ============================================================

def generate_price_movement():
    """
    42.5% chance of an increase.
    42.5% chance of a decrease.
    15% chance of no change.

    Movement ranges from $10,000 to $200,000,
    in increments of $10,000.
    """

    direction = random.choices(
        ["up", "down", "unchanged"],
        weights=[42.5, 42.5, 15],
        k=1
    )[0]

    if direction == "unchanged":
        return 0

    movement = random.randrange(
        STEP,
        MAX_WEEKLY_MOVEMENT + STEP,
        STEP
    )

    if direction == "up":
        return movement

    return -movement

def update_market(state):
    """
    Prices can only change once per market week.
    Manual workflow reruns will not reroll prices.
    """

    current_week = get_market_week_key()

    if state.get("week_key") == current_week:
        print("Market already updated this week.")
        return state

    print("Generating new weekly property prices...")

    state["previous_prices"] = state["current_prices"].copy()

    for district in BASE_PRICES:

        old_price = state["current_prices"][district]

        movement = generate_price_movement()

        new_price = clamp_price(
            district,
            old_price + movement
        )

        state["current_prices"][district] = new_price

        print(
            f"{district}: "
            f"${old_price:,} -> ${new_price:,}"
        )

    state["updated_at"] = int(
        datetime.now(timezone.utc).timestamp()
    )

    state["week_key"] = current_week

    return state

# ============================================================
# PRICE FORMATTING
# ============================================================

def format_price(price):
    return f"${price:,.0f}"

def create_price_report(state):
    lines = []

    for district in BASE_PRICES:

        previous = state["previous_prices"][district]
        current = state["current_prices"][district]

        difference = current - previous

        if difference > 0:
            status = f"🟢 ↑ +{format_price(difference)}"

        elif difference < 0:
            status = f"🔴 ↓ -{format_price(abs(difference))}"

        else:
            status = "⚪ → NO CHANGE"

        line = (
            f"**{district}** — "
            f"{format_price(current)} "
            f"({status})"
        )

        lines.append(line)

    return "\n".join(lines)

# ============================================================
# DISCORD EMBED
# ============================================================

def create_embed(state, next_update):

    timestamp = state["updated_at"]

    description = (
        "## OFFICIAL PROPERTY MARKET\n"
        "🟢 **WEEKLY MARKET REPORT**\n"
        f"🕒 Updated: <t:{timestamp}:F>\n"
        "*Times shown in your local timezone.*\n"
        "━━━━━━━━━━━━━━━━━━━━\n"
        "### DISTRICT PURCHASE PRICES\n"
        f"{create_price_report(state)}\n"
        "━━━━━━━━━━━━━━━━━━━━\n"
        "⏰ **NEXT MARKET UPDATE**\n"
        f"📅 <t:{next_update}:F>\n"
        f"🕒 <t:{next_update}:R>\n"
        "━━━━━━━━━━━━━━━━━━━━\n"
        "🏠 **PROPERTY PRICING NOTICE**\n"
        "Final property prices are subject to interior choice. "
        "Different interior selections may affect the final purchase price."
    )

    return {
        "title": "👑 PRIME CITY",
        "description": description,
        "color": 0xEC329C,
        "image": {
            "url": f"attachment://{IMAGE_NAME}"
        },
        "footer": {
            "text": "PRIME CITY REAL ESTATE • OFFICIAL MARKET BULLETIN"
        },
        "timestamp": datetime.now(timezone.utc).isoformat()
    }

# ============================================================
# DISCORD WEBHOOK HELPERS
# ============================================================

def webhook_url_with_wait(url):
    """
    Add wait=true so Discord returns the created message ID.
    """

    parts = urlsplit(url)

    query = dict(parse_qsl(parts.query))
    query["wait"] = "true"

    return urlunsplit((
        parts.scheme,
        parts.netloc,
        parts.path,
        urlencode(query),
        parts.fragment
    ))

def send_or_edit_message(state, embed):
    """
    Edit the existing permanent market post.

    If the saved message no longer exists, create a new one.
    """

    if not WEBHOOK:
        raise RuntimeError(
            "Missing PROPERTY_MARKET_DISCORD_WEBHOOK_URL secret."
        )

    if not IMAGE_FILE.exists():
        raise FileNotFoundError(
            f"District map not found: {IMAGE_FILE}"
        )

    payload = {
        "embeds": [embed],
        "attachments": [
            {
                "id": 0,
                "filename": IMAGE_NAME
            }
        ]
    }

    message_id = state.get("message_id")

    with open(IMAGE_FILE, "rb") as image_file:

        files = {
            "files[0]": (
                IMAGE_NAME,
                image_file,
                "image/png"
            )
        }

        data = {
            "payload_json": json.dumps(payload)
        }

        if message_id:

            edit_url = (
                f"{WEBHOOK}/messages/{message_id}"
            )

            response = requests.patch(
                edit_url,
                data=data,
                files=files,
                timeout=REQUEST_TIMEOUT
            )

            if response.status_code == 404:
                print(
                    "Previous market message not found. "
                    "Creating a replacement."
                )

            else:
                response.raise_for_status()
                print("Existing market message updated.")
                return message_id

    # Create a new message if there was no saved message
    # or if the previous message no longer exists.

    with open(IMAGE_FILE, "rb") as image_file:

        files = {
            "files[0]": (
                IMAGE_NAME,
                image_file,
                "image/png"
            )
        }

        data = {
            "payload_json": json.dumps(payload)
        }

        response = requests.post(
            webhook_url_with_wait(WEBHOOK),
            data=data,
            files=files,
            timeout=REQUEST_TIMEOUT
        )

        response.raise_for_status()

        result = response.json()

        new_message_id = result.get("id")

        if not new_message_id:
            raise RuntimeError(
                "Discord did not return a message ID."
            )

        print("New market message created.")

        return new_message_id

# ============================================================
# MAIN
# ============================================================

def main():

    print("========================================")
    print("       PRIME CITY PROPERTY MARKET")
    print("========================================")

    state = load_state()

    # Update prices only once per market week.
    state = update_market(state)

    # Calculate next Monday's update.
    next_update = get_next_update()

    # Build the Discord embed.
    embed = create_embed(
        state,
        next_update
    )

    # Edit the permanent post or create it if necessary.
    message_id = send_or_edit_message(
        state,
        embed
    )

    # Save message ID and market prices.
    state["message_id"] = message_id

    save_state(state)

    print("========================================")
    print("PRIME CITY MARKET UPDATE COMPLETE")
    print("========================================")

if __name__ == "__main__":
    main()
