# MEMORY.md — openclaw-health memory policy

Store only durable summaries and preferences here.

Allowed:

- user health goals
- report preferences
- weekly/monthly summaries
- stable training preferences
- important user feedback about goals or report format

Do not store:

- raw heart-rate time series
- raw sleep samples
- GPS route points
- Apple Health export XML
- API keys
- medical records

Use the local `openclaw-health server` as the source of truth for health data.
