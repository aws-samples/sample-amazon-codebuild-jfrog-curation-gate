"""Restaurant Finder Agent tools.

All tools use free, public APIs; no API keys are required.
- OpenStreetMap Overpass API for restaurant search
- wttr.in for weather
- OSRM (Open Source Routing Machine) for directions
- Nominatim (OpenStreetMap) for geocoding

The container needs outbound HTTPS to these hosts at run time. If the
Overpass API is unreachable, find_restaurants returns built-in sample data so
the demo still answers.

Please respect each service's usage policy. Nominatim allows about one
request per second, and both Nominatim and Overpass reject requests without an
identifying User-Agent. Set RESTAURANT_AGENT_USER_AGENT to identify your own
deployment (for example "my-team-restaurant-demo/1.0 (you@example.org)").
"""

import logging
import os
import re
from urllib.parse import quote

import requests
from strands import tool
from geopy.geocoders import Nominatim
from geopy.distance import geodesic

logger = logging.getLogger(__name__)

USER_AGENT = os.getenv(
    "RESTAURANT_AGENT_USER_AGENT",
    "restaurant-finder-sample/1.0 "
    "(+https://github.com/aws-samples/sample-amazon-codebuild-jfrog-curation-gate)",
)
_HEADERS = {"User-Agent": USER_AGENT}

# Shared geocoder instance with timeout
_geocoder = Nominatim(user_agent=USER_AGENT, timeout=5)

# Common city coordinates cache to avoid geocoding failures
_CITY_COORDS = {
    "new york": (40.7128, -74.0060),
    "nyc": (40.7128, -74.0060),
    "barcelona": (41.3874, 2.1686),
    "tel aviv": (32.0853, 34.7818),
    "london": (51.5074, -0.1278),
    "paris": (48.8566, 2.3522),
    "tokyo": (35.6762, 139.6503),
    "berlin": (52.5200, 13.4050),
    "rome": (41.9028, 12.4964),
    "amsterdam": (52.3676, 4.9041),
    "san francisco": (37.7749, -122.4194),
    "los angeles": (34.0522, -118.2437),
    "chicago": (41.8781, -87.6298),
    "miami": (25.7617, -80.1918),
}


def _geocode_city(city: str) -> tuple[float, float]:
    """Geocode a city name to (lat, lon) coordinates."""
    # Try cache first
    city_lower = city.lower().strip()
    if city_lower in _CITY_COORDS:
        return _CITY_COORDS[city_lower]

    # Try Nominatim
    try:
        location = _geocoder.geocode(city)
        if location:
            return location.latitude, location.longitude
    except Exception as e:
        logger.warning(f"Geocoding failed for {city}: {e}")

    raise ValueError(f"Could not geocode city: {city}")


def _fallback_restaurants(city: str, cuisine: str, limit: int) -> dict:
    """Return sample restaurant data when the API is unreachable."""
    samples = {
        "new york": {
            "italian": [
                {"name": "Carbone", "cuisine": "italian", "address": "181 Thompson St", "distance_km": 0.5, "opening_hours": "17:00-23:00"},
                {"name": "L'Artusi", "cuisine": "italian", "address": "228 W 10th St", "distance_km": 0.8, "opening_hours": "17:00-23:30"},
                {"name": "Don Angie", "cuisine": "italian", "address": "103 Greenwich Ave", "distance_km": 1.1, "opening_hours": "17:00-22:00"},
            ],
            "sushi": [
                {"name": "Sugarfish", "cuisine": "sushi", "address": "33 E 20th St", "distance_km": 1.2, "opening_hours": "11:30-22:00"},
                {"name": "Sushi Nakazawa", "cuisine": "sushi", "address": "23 Commerce St", "distance_km": 0.9, "opening_hours": "17:00-22:30"},
                {"name": "Blue Ribbon Sushi", "cuisine": "sushi", "address": "119 Sullivan St", "distance_km": 0.6, "opening_hours": "12:00-02:00"},
            ],
            "asian": [
                {"name": "RedFarm", "cuisine": "asian/dim sum", "address": "529 Hudson St", "distance_km": 0.7, "opening_hours": "17:00-23:00"},
                {"name": "Momofuku Noodle Bar", "cuisine": "asian/ramen", "address": "171 1st Ave", "distance_km": 2.1, "opening_hours": "11:30-23:00"},
                {"name": "Birds of a Feather", "cuisine": "asian/sichuan", "address": "191 Grand St", "distance_km": 1.8, "opening_hours": "11:30-22:30"},
            ],
        },
        "barcelona": {
            "sushi": [
                {"name": "Koy Shunka", "cuisine": "sushi", "address": "Carrer d'en Copons 7", "distance_km": 0.3, "opening_hours": "13:30-15:30, 20:30-23:00"},
                {"name": "Sushi Kuni", "cuisine": "sushi", "address": "Carrer de Muntaner 189", "distance_km": 1.5, "opening_hours": "13:00-16:00, 20:00-23:30"},
                {"name": "Robata", "cuisine": "sushi/japanese", "address": "Carrer de la Diputacio 295", "distance_km": 1.1, "opening_hours": "13:00-23:00"},
            ],
        },
        "tel aviv": {
            "italian": [
                {"name": "Oca", "cuisine": "italian", "address": "Nahalat Binyamin 23", "distance_km": 0.4, "opening_hours": "12:00-23:00"},
                {"name": "Pastina", "cuisine": "italian", "address": "Rothschild Blvd 27", "distance_km": 0.6, "opening_hours": "12:00-23:30"},
            ],
        },
    }
    city_lower = city.lower().strip()
    cuisine_lower = cuisine.lower().strip()
    city_data = samples.get(city_lower, samples.get("new york"))
    restaurants = city_data.get(cuisine_lower, list(city_data.values())[0] if city_data else [])
    return {
        "city": city,
        "cuisine": cuisine,
        "count": min(len(restaurants), limit),
        "restaurants": restaurants[:limit],
        "source": "built-in sample data (Overpass API unavailable)",
    }


def _safe_cuisine(cuisine: str) -> str:
    """Keep only characters that are safe inside the Overpass regex filter."""
    return re.sub(r"[^A-Za-z0-9 _-]", "", cuisine).strip()[:40]


@tool
def find_restaurants(city: str, cuisine: str, limit: int = 5) -> dict:
    """Find restaurants by city and cuisine type.

    Uses the OpenStreetMap Overpass API to search for restaurants
    matching the given cuisine in the specified city.

    Args:
        city: The city to search in (e.g., "Barcelona", "Tel Aviv")
        cuisine: The type of cuisine (e.g., "sushi", "italian", "mexican")
        limit: Maximum number of results to return (default: 5)

    Returns:
        A dictionary with restaurant results including name, address, and coordinates.
    """
    try:
        lat, lon = _geocode_city(city)
    except ValueError as e:
        return {"error": str(e), "restaurants": []}

    cuisine_filter = _safe_cuisine(cuisine)
    if not cuisine_filter:
        return {"error": "Please name a cuisine (letters, digits, spaces).", "restaurants": []}

    # Search within ~3km radius using Overpass API
    radius = 3000
    overpass_query = f"""
    [out:json][timeout:25];
    (
      node["amenity"="restaurant"]["cuisine"~"{cuisine_filter}",i]
        (around:{radius},{lat},{lon});
      way["amenity"="restaurant"]["cuisine"~"{cuisine_filter}",i]
        (around:{radius},{lat},{lon});
    );
    out center body;
    """

    overpass_url = "https://overpass-api.de/api/interpreter"
    try:
        response = requests.post(
            overpass_url, data={"data": overpass_query}, headers=_HEADERS, timeout=10
        )
        if response.status_code != 200 or not response.text.startswith('{'):
            logger.warning(f"Overpass API returned status={response.status_code}, body={response.text[:100]}")
            return _fallback_restaurants(city, cuisine, limit)
    except requests.exceptions.RequestException as e:
        logger.warning(f"Overpass API request failed: {e}")
        return _fallback_restaurants(city, cuisine, limit)

    if response.status_code != 200:
        return _fallback_restaurants(city, cuisine, limit)

    data = response.json()
    elements = data.get("elements", [])

    restaurants = []
    for element in elements[:limit]:
        tags = element.get("tags", {})
        # Get coordinates (node vs way center)
        if element["type"] == "node":
            r_lat, r_lon = element["lat"], element["lon"]
        else:
            center = element.get("center", {})
            r_lat, r_lon = center.get("lat"), center.get("lon")

        restaurant = {
            "name": tags.get("name", "Unnamed Restaurant"),
            "cuisine": tags.get("cuisine", cuisine),
            "address": tags.get("addr:street", "Address not available"),
            "house_number": tags.get("addr:housenumber", ""),
            "phone": tags.get("phone", "Not available"),
            "website": tags.get("website", "Not available"),
            "opening_hours": tags.get("opening_hours", "Not available"),
            "lat": r_lat,
            "lon": r_lon,
            "distance_km": round(geodesic((lat, lon), (r_lat, r_lon)).km, 2) if r_lat and r_lon else None,
        }
        restaurants.append(restaurant)

    # Sort by distance
    restaurants.sort(key=lambda r: r.get("distance_km") or 999)

    return {
        "city": city,
        "cuisine": cuisine,
        "count": len(restaurants),
        "restaurants": restaurants,
    }


@tool
def get_weather(city: str) -> dict:
    """Get current weather for a city (relevant for outdoor dining recommendations).

    Uses the wttr.in public API — no authentication needed.

    Args:
        city: The city to get weather for (e.g., "Barcelona", "New York")

    Returns:
        A dictionary with current weather conditions including temperature,
        description, humidity, and wind.
    """
    url = f"https://wttr.in/{quote(city)}?format=j1"
    try:
        response = requests.get(url, headers=_HEADERS, timeout=5)
    except requests.exceptions.RequestException as e:
        logger.warning(f"Weather API request failed: {e}")
        return {"error": f"Weather API request failed: {str(e)}"}

    if response.status_code != 200:
        return {"error": f"Weather API error: {response.status_code}"}

    data = response.json()
    current = data.get("current_condition", [{}])[0]

    return {
        "city": city,
        "temperature_c": current.get("temp_C", "N/A"),
        "temperature_f": current.get("temp_F", "N/A"),
        "description": current.get("weatherDesc", [{}])[0].get("value", "N/A"),
        "humidity": f"{current.get('humidity', 'N/A')}%",
        "wind_kmph": current.get("windspeedKmph", "N/A"),
        "wind_direction": current.get("winddir16Point", "N/A"),
        "feels_like_c": current.get("FeelsLikeC", "N/A"),
        "uv_index": current.get("uvIndex", "N/A"),
        "outdoor_dining_recommendation": _outdoor_dining_rec(current),
    }


def _outdoor_dining_rec(conditions: dict) -> str:
    """Generate an outdoor dining recommendation based on weather."""
    try:
        temp = int(conditions.get("temp_C", 0))
        humidity = int(conditions.get("humidity", 0))
        wind = int(conditions.get("windspeedKmph", 0))
    except (ValueError, TypeError):
        return "Unable to assess conditions"

    if temp < 10:
        return "Too cold for outdoor dining — indoor seating recommended"
    elif temp > 35:
        return "Very hot — look for shaded terraces or indoor AC"
    elif wind > 30:
        return "Windy conditions — indoor dining recommended"
    elif humidity > 85:
        return "Very humid — indoor dining with AC recommended"
    elif 18 <= temp <= 28 and wind < 20:
        return "Perfect weather for outdoor dining!"
    else:
        return "Outdoor dining is possible but check for shade/shelter"


@tool
def get_directions(from_place: str, to_place: str) -> dict:
    """Get walking and driving directions between two places.

    Uses OSRM (Open Source Routing Machine) for routing — no auth needed.
    Places can be city names, addresses, or "lat,lon" coordinates.

    Args:
        from_place: Starting location (city name, address, or "lat,lon")
        to_place: Destination (city name, address, or "lat,lon")

    Returns:
        A dictionary with walking and driving distance and estimated time.
    """
    # Geocode places if they're not already coordinates
    try:
        from_coords = _parse_or_geocode(from_place)
        to_coords = _parse_or_geocode(to_place)
    except ValueError as e:
        return {"error": str(e)}

    results = {}
    for profile in ["foot", "car"]:
        osrm_url = (
            f"https://router.project-osrm.org/route/v1/{profile}/"
            f"{from_coords[1]},{from_coords[0]};{to_coords[1]},{to_coords[0]}"
            f"?overview=false"
        )
        try:
            response = requests.get(osrm_url, headers=_HEADERS, timeout=5)
        except requests.exceptions.RequestException as e:
            logger.warning(f"OSRM request failed for {profile}: {e}")
            continue

        if response.status_code == 200:
            data = response.json()
            if data.get("routes"):
                route = data["routes"][0]
                distance_km = round(route["distance"] / 1000, 2)
                duration_min = round(route["duration"] / 60, 1)
                results[profile] = {
                    "distance_km": distance_km,
                    "duration_minutes": duration_min,
                    "duration_text": _format_duration(duration_min),
                }

    return {
        "from": from_place,
        "to": to_place,
        "walking": results.get("foot", {"error": "Route not available"}),
        "driving": results.get("car", {"error": "Route not available"}),
    }


@tool
def translate_menu_item(text: str, to_language: str) -> dict:
    """Translate a menu item or restaurant description to another language.

    This tool uses the agent's LLM capability to translate text,
    making it useful for understanding menus in foreign languages.

    Args:
        text: The text to translate (menu item, description, etc.)
        to_language: Target language (e.g., "English", "Spanish", "Hebrew")

    Returns:
        A dictionary with the original text and translation instructions.
        The actual translation is performed by the LLM processing the tool result.
    """
    return {
        "original_text": text,
        "target_language": to_language,
        "instruction": f"Please translate '{text}' to {to_language}. "
        f"If it's a dish name, also provide a brief description of what the dish is.",
    }


def _parse_or_geocode(place: str) -> tuple[float, float]:
    """Parse 'lat,lon' string or geocode a place name."""
    # Try parsing as coordinates first
    if "," in place:
        parts = place.split(",")
        if len(parts) == 2:
            try:
                return float(parts[0].strip()), float(parts[1].strip())
            except ValueError:
                pass

    # Try cache
    place_lower = place.lower().strip()
    if place_lower in _CITY_COORDS:
        return _CITY_COORDS[place_lower]

    # Geocode the place name
    try:
        location = _geocoder.geocode(place)
        if location:
            return location.latitude, location.longitude
    except Exception as e:
        logger.warning(f"Geocoding failed for {place}: {e}")

    raise ValueError(f"Could not find location: {place}")


def _format_duration(minutes: float) -> str:
    """Format duration in minutes to a human-readable string."""
    if minutes < 60:
        return f"{int(minutes)} min"
    hours = int(minutes // 60)
    remaining_min = int(minutes % 60)
    if remaining_min == 0:
        return f"{hours} hr"
    return f"{hours} hr {remaining_min} min"
