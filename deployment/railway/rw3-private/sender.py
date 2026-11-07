"""Poll the private dispatch API and send one signed request per durable lease."""

import http.client
import json
import os
import time
from contextlib import closing

from protocol import deliver_once

ROUTE = "/api/v1/integrations/deliveries"


def control(token, path, headers=None):
    with closing(http.client.HTTPConnection("health-server.railway.internal", 8787, timeout=3)) as conn:
        conn.request("POST", ROUTE + path, headers={"Authorization": "Bearer " + token, **(headers or {})})
        response = conn.getresponse()
        data = response.read(65537)
        if len(data) > 65536:
            raise ValueError("dispatch response exceeds limit")
        return response.status, data


def main():
    token = os.environ["RW3_DISPATCH_TOKEN"]
    secret = os.environ["RW3_SIGNING_SECRET"]
    if min(len(token), len(secret)) < 32 or token == secret:
        raise ValueError("separate dispatch and signing credentials required")
    while True:
        try:
            status, payload = control(token, "/claim")
            if status == 204:
                time.sleep(1)
                continue
            if status != 200:
                raise RuntimeError("dispatch unavailable")
            job = json.loads(payload)
            event = job["event"]
            result = deliver_once(event, secret)
            status, _ = control(token, "/" + event["event_id"] + "/result",
                                {"X-Delivery-Lease": job["lease"], "X-Delivery-Result": result})
            if status not in (204, 409):
                raise RuntimeError("dispatch result unavailable")
        except (OSError, http.client.HTTPException, ValueError, RuntimeError):
            # An unconfirmed claim or result returns to the server's lease/retry rules.
            time.sleep(1)


if __name__ == "__main__":
    main()
