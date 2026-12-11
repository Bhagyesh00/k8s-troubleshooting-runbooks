# Runbook: TLS certificate expiry

## Symptoms
- Browsers show "Your connection is not private" (`NET::ERR_CERT_DATE_INVALID`).
- `curl` fails with `SSL certificate problem: certificate has expired` (exit code 60).
- Clients of an API fail the TLS handshake. Health checks that use HTTPS go red.
- Alert examples: "certificate expires in less than 14 days", "TLS handshake errors".

## Checks (run in this order)
```bash
# 1. What certificate does the endpoint serve right now, and until when?
echo | openssl s_client -connect <host>:443 -servername <host> 2>/dev/null \
  | openssl x509 -noout -subject -issuer -enddate

# 2. Same check for a host list, or for all TLS Secrets of a namespace (script in this repo)
./scripts/check-cert-expiry.sh -d 30 <host> <host2>
./scripts/check-cert-expiry.sh -n <namespace>

# 3. Which Secret does the Ingress use?
kubectl get ingress <ingress> -n <namespace> -o jsonpath='{.spec.tls}{"\n"}'

# 4. What is inside that Secret?
kubectl get secret <secret> -n <namespace> -o jsonpath='{.data.tls\.crt}' \
  | base64 -d | openssl x509 -noout -subject -issuer -dates

# 5. If cert-manager issues the certificate (not part of the lab)
kubectl get certificate,certificaterequest,order,challenge -n <namespace>
kubectl describe certificate <name> -n <namespace>
kubectl logs -n cert-manager deploy/cert-manager --tail=50
```

Compare check 1 with check 4:
- Secret is new but the endpoint still serves the old certificate: the controller has not reloaded it, or it serves another Secret, or the request hits another listener (see the SNI note below).
- Secret itself is old: nobody renewed it. Find out why (renewal job, DNS or HTTP challenge failing, a Secret that was created by hand).

## Cause
- The certificate reached its `notAfter` date and nothing replaced it. The usual reasons are: a manually created Secret that nobody tracked, a failed automatic renewal (ACME challenge blocked, DNS token expired, issuer misconfigured), or a renewed Secret that was not picked up.

## Fix
1. Get a new certificate and key from your CA, or let the issuer renew it. For cert-manager, check the `Certificate` status and the failing `Order` or `Challenge`, fix the reason (DNS, ingress route for the challenge, credentials), and the renewal follows.
2. For a manually managed certificate, replace the Secret in place:
   ```bash
   kubectl create secret tls <secret> -n <namespace> --cert=tls.crt --key=tls.key \
     --dry-run=client -o yaml | kubectl apply -f -
   ```
   Most ingress controllers watch the Secret and reload it by themselves. If yours does not, restart it: `kubectl rollout restart deployment/<controller> -n <controller-namespace>`.
3. Roll back: keep the old Secret manifest (`kubectl get secret <secret> -n <namespace> -o yaml > secret-backup.yaml`, keep it private, it holds the key) and re-apply it if the new certificate is wrong (wrong host, missing chain).
4. Make sure the file has the full chain (leaf first, then intermediates). A missing intermediate shows up as `unable to verify the first certificate` in some clients.

## Verify
```bash
echo | openssl s_client -connect <host>:443 -servername <host> 2>/dev/null | openssl x509 -noout -enddate
./scripts/check-cert-expiry.sh -n <namespace> <host>      # exit code 0
curl -sS -o /dev/null -w "%{http_code}\n" https://<host>/  # 200, no certificate error
```

## Prevention
- Automate issuance and renewal (cert-manager with ACME, or the cloud load balancer's managed certificates).
- Run `scripts/check-cert-expiry.sh` on a schedule (cron, CI schedule). It exits with 1 when any certificate has fewer days left than the threshold (30 by default), so the job fails and alerts.
- Alert on the metric, for example cert-manager `certmanager_certificate_expiration_timestamp_seconds` or the blackbox exporter `probe_ssl_earliest_cert_expiry`, at 21 and 7 days.
- Keep an inventory of certificates and owners, including internal ones.

## Example output (from the lab)
The certificate is a self-signed, 1-day certificate. It was created with openssl and stored as a TLS Secret in the lab namespace. A second Secret has a 90-day certificate and a third Secret is not of type `kubernetes.io/tls` (it is ignored by the script).

```text
$ openssl req -x509 -newkey rsa:2048 -nodes -keyout tls.key -out tls.crt -days 1 -subj "/CN=web.localtest.me"
$ kubectl create secret tls web-tls -n lab --cert=tls.crt --key=tls.key
secret/web-tls created

$ ./scripts/check-cert-expiry.sh -n lab
OK     secret/lab/long-tls: 89 days left (expires Mar  7 05:46:58 2027 GMT)
WARN   secret/lab/web-tls: 0 days left [about 23 hours] (expires Dec  8 05:46:47 2026 GMT)
$ echo $?
1

$ ./scripts/check-cert-expiry.sh -d 0 -n lab      # lower threshold, so no warning
OK     secret/lab/long-tls: 89 days left (expires Mar  7 05:46:58 2027 GMT)
OK     secret/lab/web-tls: 0 days left [about 23 hours] (expires Dec  8 05:46:47 2026 GMT)
$ echo $?
0

$ ./scripts/check-cert-expiry.sh example.com
OK     example.com: 77 days left (expires Feb 22 23:53:08 2027 GMT)

$ ./scripts/check-cert-expiry.sh localhost:1
ERROR  localhost:1: could not read the certificate
```

Serving the Secret through the ingress (Traefik port-forwarded on local port 28081) and replacing it:

```text
$ kubectl port-forward -n traefik svc/traefik 28081:443 &
$ kubectl patch ingress web -n lab --type=merge \
    -p '{"spec":{"tls":[{"hosts":["web.localtest.me"],"secretName":"web-tls"}]}}'
$ echo | openssl s_client -connect 127.0.0.1:28081 -servername web.localtest.me 2>/dev/null \
    | openssl x509 -noout -subject -issuer -enddate
subject=CN=web.localtest.me
issuer=CN=web.localtest.me
notAfter=Dec  8 05:46:47 2026 GMT

# replace the Secret with a 90-day certificate
$ kubectl create secret tls web-tls -n lab --cert=c3.crt --key=k3.key --dry-run=client -o yaml | kubectl apply -f -
secret/web-tls configured
$ echo | openssl s_client -connect 127.0.0.1:28081 -servername web.localtest.me 2>/dev/null | openssl x509 -noout -enddate
notAfter=Mar  7 05:47:27 2027 GMT
```

The first `kubectl apply` on a Secret made with `kubectl create` also prints a warning about the missing last-applied-configuration annotation. It is harmless.

SNI note: the script sends the host name from its argument as SNI. For `localhost:28081` the name is `localhost`, which no Ingress rule matches, so Traefik served its built-in default certificate (364 days) and not the `web-tls` certificate:

```text
$ ./scripts/check-cert-expiry.sh -d 2 localhost:28081
OK     localhost:28081: 364 days left (expires Dec  7 05:47:17 2027 GMT)
```

So when you check through a port-forward, use `openssl s_client -servername <real-host>` as shown above, or use the `-n` option to read the Secret directly.
