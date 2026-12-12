# TagGuard
### Scalable Measurement Tag Auditing & Regression Detection Platform

TagGuard is a production-oriented measurement auditing platform designed to help advertisers, agencies, and technical teams automatically monitor website conversion tracking, identify measurement failures, and detect tracking regressions across multiple landing pages.

Instead of manually debugging individual websites, TagGuard uses automated browser-based scanning, deterministic validation rules, and historical scan comparisons to identify tracking issues at scale.

---

## Problem Statement

Advertising platforms depend on accurate conversion measurement to evaluate campaign performance and optimize advertising spend.

However, measurement implementations can silently break due to:

- Missing conversion tags.
- Duplicate conversion events.
- Incorrect conversion values or currencies.
- Tracking events firing on unintended pages.
- Consent-related tracking violations.
- Failed measurement requests.
- Unexpected changes after website deployments.

Manually auditing hundreds of landing pages is time-consuming and difficult to maintain.

**TagGuard automates this process through scalable website scanning, rule-based validation, and scan-to-scan regression detection.**

## Key Features

- **Automated Website Auditing:** Scan multiple landing pages using Playwright-powered browser automation.
- **Measurement Request Capture:** Monitor network requests, dataLayer events, and observable consent signals.
- **Deterministic Rule Engine:** Identify missing tags, duplicate events, incorrect values, currency mismatches, and other tracking issues.
- **Regression Detection:** Compare current scans against historical baselines to identify newly introduced issues.
- **Bulk URL Management:** Import and organize multiple landing pages through CSV.
- **Distributed Job Processing:** Execute scans asynchronously using a PostgreSQL-backed job queue.
- **Worker Recovery:** Support job leasing, retries, heartbeat monitoring, and crash recovery.
- **Multi-Tenant Architecture:** Isolate organizations, projects, users, and their scan data.
- **Notification System:** Deliver regression alerts through in-app notifications and webhooks.
- **Analytics Dashboard:** Monitor website health, scan activity, findings, and regression trends.

## System Architecture

```mermaid
flowchart TD
    A[Angular Dashboard] --> B[Spring Boot REST API]
    B --> C[(PostgreSQL)]
    B --> D[Job Queue]
    D --> E[Playwright Workers]
    E --> F[Target Websites]
    F --> G[Network Request Capture]
    G --> H[Deterministic Rule Engine]
    H --> I[Scan Findings]
    I --> C
    C --> J[Regression Detection]
    J --> K[Alerts and Notifications]
    K --> A
```

## Technology Stack

| Layer | Technologies |
|---|---|
| Frontend | Angular, TypeScript |
| Backend | Java 21, Spring Boot |
| Database | PostgreSQL, JSONB |
| Browser Automation | Playwright, Chromium |
| Job Processing | PostgreSQL, SKIP LOCKED |
| Security | Spring Security, JWT |
| Testing | JUnit 5, Mockito, Testcontainers |
| API Documentation | OpenAPI / Swagger |
| Infrastructure | Docker, Docker Compose |
| CI/CD | GitHub Actions |

## Core Modules

### 1. Website Scanning Engine

Uses Playwright workers to navigate target landing pages, capture measurement-related network requests, monitor dataLayer events, and record scan metadata.

### 2. Measurement Rule Engine

Applies configurable deterministic rules to captured tracking data.

Each finding includes:
- Rule identifier.
- Issue description.
- Severity.
- Supporting evidence.
- Recommended remediation.

### 3. Regression Detection

Compares current scan results with previous successful scans to identify newly introduced measurement failures and unexpected tracking changes.

### 4. Distributed Job Processing

Uses PostgreSQL-based job claiming with `FOR UPDATE SKIP LOCKED` to coordinate multiple workers.

Supports:
- Atomic job claiming.
- Job leasing.
- Worker heartbeats.
- Retry policies.
- Idempotent processing.
- Crash recovery.

### 5. Analytics and Monitoring

Provides an overview of monitored websites, scan success rates, open findings, critical issues, and regression history.

## Project Structure

```text
TagGuard/
├── frontend/
│   ├── src/
│   ├── angular.json
│   └── package.json
│
├── backend/
│   ├── src/
│   │   ├── main/
│   │   │   ├── java/
│   │   │   └── resources/
│   │   └── test/
│   └── pom.xml
│
├── worker/
│   ├── src/
│   ├── tests/
│   └── package.json
│
├── demo-site/
│   ├── pages/
│   └── scenarios/
│
├── docs/
│   ├── architecture.md
│   ├── database-schema.md
│   ├── security.md
│   ├── deployment.md
│   └── testing.md
│
├── docker-compose.yml
├── .env.example
├── .github/
│   └── workflows/
│
└── README.md
```

*The structure above represents the intended repository organization; adjust it to match the implemented codebase.*

## Getting Started

### Prerequisites

- Java 21
- Node.js (compatible with the frontend and worker)
- Docker and Docker Compose
- Git

### 1. Clone the repository

```bash
git clone https://github.com/YOUR_USERNAME/TagGuard.git

cd TagGuard
```

### 2. Configure environment variables

```bash
cp .env.example .env
```

Configure the required database credentials, JWT secret, and notification settings.

Never commit real secrets to GitHub.

### 3. Start the application

```bash
docker compose up --build
```

### 4. Access the application

Use the URLs configured in your Docker Compose file.

Typical local development endpoints:

| Service | URL |
|---|---|
| Frontend | http://localhost:4200 |
| Backend API | http://localhost:8080 |
| Swagger UI | http://localhost:8080/swagger-ui/index.html |
| Demo Website | http://localhost:3000 |

These ports are expected development defaults; verify them against the actual configuration.

## Example Workflow

1. Register and create an organization.
2. Create a project.
3. Add landing page URLs.
4. Start a website audit.
5. Playwright workers scan the configured websites.
6. Captured measurement data is processed by the rule engine.
7. Findings are stored in PostgreSQL.
8. Compare the latest scan with the previous baseline.
9. Review new regressions in the dashboard.
10. Receive notifications for important tracking failures.

## Testing

Run backend tests:

```bash
cd backend
./mvnw test
```

Run frontend tests:

```bash
cd frontend
npm install
npm test
```

Run worker tests:

```bash
cd worker
npm install
npm test
```

Run the complete Docker environment:

```bash
docker compose up --build
```

Verify actual test scripts and commands against the repository configuration.

## Performance and Reliability

TagGuard is designed to evaluate real engineering characteristics, including:

- Pages scanned per minute.
- Scan completion rate.
- API p95 latency.
- Worker throughput.
- Rule detection precision and recall.
- Recovery after worker failures.
- Job retry and duplicate execution behavior.

Performance results should be measured using reproducible benchmark scenarios and documented with the actual environment and test configuration.

## Security Considerations

Since TagGuard scans user-provided URLs, security is a critical part of the architecture.

The platform is designed to incorporate:

- SSRF protection.
- Private and internal IP blocking.
- DNS rebinding protection.
- Browser worker network isolation.
- Sensitive request-data redaction.
- Organization-level access control.
- Secure credential management.
- API authentication and authorization.

Only scan websites you own or are explicitly authorized to audit.

## Roadmap

- [ ] Authentication and multi-tenant architecture.
- [ ] Website and project management.
- [ ] Playwright scanning workers.
- [ ] Measurement request capture.
- [ ] Deterministic validation engine.
- [ ] Scan comparison and regression detection.
- [ ] Distributed job processing.
- [ ] Angular analytics dashboard.
- [ ] Webhook and Slack notifications.
- [ ] Automated integration and security testing.
- [ ] Docker-based deployment.
- [ ] Cloud deployment and performance benchmarking.

## Engineering Principles

TagGuard prioritizes:

- Reliability over unnecessary complexity.
- Deterministic and explainable detection.
- Scalable asynchronous processing.
- Secure handling of untrusted URLs.
- Maintainable backend architecture.
- Measurable performance.
- Automated testing and reproducible deployment.

## License

This project is licensed under the MIT License. See the LICENSE file for details.

---

**TagGuard — Making measurement failures visible before they impact campaign performance.**
