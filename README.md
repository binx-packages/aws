# aws

What every Amazon Web Services package for [BinX](https://binx-lang.org) needs, written in BinX: finding credentials and the region the way the AWS SDKs do, signing requests (Signature Version 4), and calling a service's API with retries, failures you can match on, and tracing.

The [sqs](https://github.com/binx-packages/sqs) package is built on it. Programs rarely call it directly, apart from `aws.session()` and its settings.

```
import aws

fn main() -> ! {
  let s = aws.session()?       // the region and credentials, from the environment, profiles, SSO, roles, ECS, EKS or EC2
  print(s.region)

  let answer = s.call_json("sqs", "AmazonSQS.ListQueues", "\{}")?
  print(answer)
}
```

## Contents

- [Sessions](#sessions)
- [Where credentials come from](#where-credentials-come-from)
- [Regions and addresses](#regions-and-addresses)
- [Calling an API](#calling-an-api)
- [Failures](#failures)
- [Tracing](#tracing)
- [Signing yourself](#signing-yourself)
- [Compared with Go and Rust](#compared-with-go-and-rust)
- [Tests](#tests)

## Sessions

A session holds what calls need: the region, credentials kept fresh, the profile's addresses, time limits and retries. Copies are cheap, and every process of a program can use the same one.

| Function | Gives |
|---|---|
| `aws.session()` | A session with the region and credentials found as the SDKs find them. Credentials are looked for now, so a program without any fails at the start, not on its first call. |
| `aws.session_in(region)` | The same, in a region you give. |
| `aws.session_with(region, aws.credentials(key, secret, token))` | Credentials you give: nothing is looked for. |
| `aws.session_from(region, find)` | Credentials from a function of yours, asked again before they expire (see [A source of your own](#a-source-of-your-own)). |
| `s.in_region(region)` | The same session in another region. |
| `s.with_credentials(c)` | The same session with other credentials. |
| `s.with_timeout(ms)` | Each attempt waits at most `ms` milliseconds (30 s by default). |
| `s.with_attempts(n)` | How many times in all a call is tried when it fails in a way worth trying again (3 by default; `AWS_MAX_ATTEMPTS` or the profile's `max_attempts` change the default). |
| `s.traced(start, end)` | Calls reported to your tracer (see [Tracing](#tracing)). |
| `s.credentials()` | The credentials to sign with now. |
| `s.endpoint(service, host)` | A service's address for this session. |

**Temporary credentials stay fresh.** Credentials from a role, SSO, a container or EC2 expire. A session keeps them in one process of its own, which fetches new ones 5 minutes before they expire, once for every process that uses the session. If fetching fails while the old ones still work, the old ones are used meanwhile.

**Secrets stay hidden.** The secret key and session token are [`#[Sensitive]`](https://binx-lang.org/docs/attributes): logs and `json.encode` write `"[hidden]"` instead.

## Where credentials come from

In the SDKs' order. The first that has credentials gives them. One that is set up but fails, like a profile naming a role that can't be assumed, is a failure rather than a silent fall to the next, as in the SDKs.

| Where | Set up with |
|---|---|
| The environment | `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`, and `AWS_SESSION_TOKEN` for temporary ones |
| A web identity token (Kubernetes' IRSA, GitHub Actions' OIDC) | `AWS_WEB_IDENTITY_TOKEN_FILE`, `AWS_ROLE_ARN`, `AWS_ROLE_SESSION_NAME`: exchanged with STS |
| A profile (`AWS_PROFILE`, or `default`) in `~/.aws/credentials` and `~/.aws/config` (`AWS_SHARED_CREDENTIALS_FILE` and `AWS_CONFIG_FILE` move them) | Keys; a role (`role_arn` with `source_profile`, `credential_source` or `web_identity_token_file`, plus `external_id`, `duration_seconds`, `role_session_name`); IAM Identity Center (`sso_session`, or the older `sso_start_url` and `sso_region`) |
| A container (ECS, EKS Pod Identity) | `AWS_CONTAINER_CREDENTIALS_RELATIVE_URI` or `_FULL_URI`, with `AWS_CONTAINER_AUTHORIZATION_TOKEN` or `_TOKEN_FILE` |
| An EC2 instance's role | The instance metadata service, IMDSv2, falling back to IMDSv1 when the service gives no tokens (unless `AWS_EC2_METADATA_V1_DISABLED=true`). `AWS_EC2_METADATA_DISABLED=true` skips it; `AWS_EC2_METADATA_SERVICE_ENDPOINT` moves it. |

**SSO logins are refreshed.** A login from `aws sso login` that is about to expire is refreshed with its refresh token, as the AWS CLI does, and saved back to `~/.aws/sso/cache` for the next program.

**Not supported, said clearly:**

- A profile with `credential_process` names a program to start. This package starts none, so that it never needs that permission: such a profile gets an `Invalid` failure that says so, and your program can start it (below).
- A role that needs an MFA code (`mfa_serial`): a program can't type the code. Yours can ask for it, and give the keys to the session (below).

### A source of your own

`aws.session_from(region, find)` takes the credentials from a function: a vault, a program that prints them, a role that needs a code. The function is called at once, so a program without credentials fails when it starts, and again 5 minutes before they expire: once for every process that uses the session.

```binx
import aws
import command

fn keys() -> aws.Credentials! {
  let got = command.new("/usr/local/bin/keys").arg("--json").within(10_000).run()?.check()?
  aws.process_credentials(got.output())
}

fn main() -> ! {
  let s = aws.session_from("ca-central-1", keys)
  print(s.credentials()?.source)
}
```

`aws.process_credentials(text)` reads the form that every AWS tool prints for `credential_process`. Its failures never show what was printed, which could hold the secret.

## Regions and addresses

**The region:** `AWS_REGION`, `AWS_DEFAULT_REGION`, the profile's `region`, then the EC2 instance's own. `aws.find_region()` gives it, or `""` if nothing says.

**A service's address**, in the SDKs' order:

1. `AWS_ENDPOINT_URL_<SERVICE>` (`AWS_ENDPOINT_URL_SQS`);
2. `AWS_ENDPOINT_URL`;
3. the profile's `services` section;
4. the profile's `endpoint_url`;
5. AWS's own: `https://sqs.ca-central-1.amazonaws.com`, with `.amazonaws.com.cn` in China, FIPS endpoints with `AWS_USE_FIPS_ENDPOINT=true`, and IPv6 ones with `AWS_USE_DUALSTACK_ENDPOINT=true`.

`AWS_IGNORE_CONFIGURED_ENDPOINT_URLS=true`, or the profile's `ignore_configured_endpoint_urls = true`, skips the first four. Pointing a service elsewhere is how programs reach LocalStack, ElasticMQ or a proxy:

```
[default]
services = local

[services local]
sqs =
  endpoint_url = http://localhost:9324
```

## Calling an API

`s.call_json(service, target, body)` calls an API that speaks AWS's JSON protocol (SQS, DynamoDB, CloudWatch Logs, Kinesis...). `target` is the operation, like `"AmazonSQS.SendMessage"`, and `body` its JSON. It gives the answer's JSON.

- **Retries:** throttling, AWS's server errors and network failures are tried again, up to the session's attempts, with growing pauses (100 ms doubled each time, up to 20 s, a random part of it), as the SDKs' standard mode does. A mistake (an `Invalid` request, say) isn't tried again.
- **A clock that's off:** AWS refuses signatures more than 5 minutes away from its own time. When it does, its `Date` header says by how much, and the call is signed again with that, at once, as the SDKs do.

## Failures

Every failure has a kind you can match on, with AWS's error code in the field `code`, the HTTP status in `status`, AWS's request id in `request_id`, and SQS's older code in `query_code`:

| Kind | When |
|---|---|
| `Unauthorized` | The credentials are wrong or expired, none were found, or an SSO login has expired. |
| `Forbidden` | They're right, but not allowed this. |
| `NotFound` | What was named doesn't exist (a queue, a table). |
| `Conflict` | It exists already, or something else is under way. |
| `Invalid` | A parameter or a setting isn't right. |
| `Unavailable` | Throttled, AWS's side failed, or the network did, after the retries. |
| `Failed` | Anything else, like an answer that can't be read. |

## Tracing

`s.traced(start, end)` reports each call. `start` gets [OpenTelemetry](https://opentelemetry.io)'s attributes as name, value pairs (`rpc.system` `aws-api`, `rpc.service`, `rpc.method`, `cloud.region`, `server.address`) and gives back a token. `end` gets the token and what happened: `aws.attempts` when it took more than one, and on failure `error.type`, `error.message`, `aws.request_id` and `http.response.status_code`. The [observe](https://github.com/binx-packages/observe) package turns them into spans.

## Signing yourself

`aws.sign(method, url, headers, body, service, region, credentials, time)` gives the headers to send with a request (`authorization`, `x-amz-date`, `host`, `x-amz-security-token` for temporary credentials, and yours), for APIs this package doesn't call for you. It's checked against AWS's own published examples.

**S3 signs differently** (the path is encoded once, and the body's hash is a header), so it has its own functions. The s3 package uses them:

| Function | Gives |
|---|---|
| `aws.sign_s3(method, url, headers, payload, region, credentials, time)` | The headers to send. `payload` is the body's SHA-256 in hex, or `aws.UNSIGNED_PAYLOAD`. |
| `aws.presign_s3(method, url, headers, expires_s, region, credentials, time)` | An address anyone can use for that one request, for 1 second to 7 days. The `headers` given must be sent with it, exactly. |

For packages with a retry loop of their own, `aws.backoff(attempt)` gives the pause before the next attempt, in milliseconds, and `aws.server_time(date)` reads an HTTP `Date` header.

## Compared with Go and Rust

With Go's [aws-sdk-go-v2](https://github.com/aws/aws-sdk-go-v2) (`config`, `credentials`, `aws/retry`) and Rust's [aws-config](https://crates.io/crates/aws-config) and `aws-smithy-runtime`:

| | aws (BinX) | Go | Rust |
|---|---|---|---|
| Environment, profiles, both files | ✅ | ✅ | ✅ |
| Roles: `source_profile`, `credential_source`, external id, duration | ✅ | ✅ | ✅ |
| Roles that need an MFA code | ✅ with a function you write | ✅ with a function you write | ❌ |
| Web identity (IRSA, OIDC) | ✅ | ✅ | ✅ |
| IAM Identity Center (SSO), with refresh | ✅ | ✅ | ✅ |
| `credential_process` | ✅ with a function you write | ✅ | ✅ |
| A source of your own | ✅ | ✅ | ✅ |
| ECS and EKS Pod Identity | ✅ | ✅ | ✅ |
| EC2 IMDSv2, IMDSv1 fallback | ✅ | ✅ | ✅ |
| Credentials refreshed before they expire | ✅ | ✅ | ✅ |
| Region chain | ✅ | ✅ | ✅ |
| Endpoints from the environment, profile, `services` sections | ✅ | ✅ | ✅ |
| FIPS and dual-stack endpoints | ✅ | ✅ | ✅ |
| Retries with backoff and jitter, `max_attempts` | ✅ | ✅ | ✅ |
| Retry quota and adaptive mode (rate limiting on the client) | ❌ | ✅ | ✅ |
| Clock skew corrected | ✅ per call | ✅ remembered | ✅ remembered |
| Signature Version 4 | ✅ | ✅ | ✅ |
| S3's signing and presigned addresses | ✅ | ✅ in its S3 package | ✅ in its S3 crate |
| Signature Version 4a (multi-region) | ❌ | ✅ | ✅ |
| Protocols | JSON | All | All |
| Tracing | ✅ OpenTelemetry attributes | ✅ middleware | ✅ interceptors |
| Failures matched by kind | ✅ | ✅ by error type | ✅ by error type |

The ❌ rows are on BinX's [roadmap](https://binx-lang.org/docs/roadmap).

## Tests

```
./test.sh
```

No AWS account is needed. Pretend servers play STS, IAM Identity Center, the container and EC2 credential endpoints, and AWS's JSON APIs; signing, S3's included, is checked against AWS's published examples. Every line of the package runs (100% coverage), on Linux and macOS, on every push and once a week.

## License

[Apache-2.0](LICENSE).
