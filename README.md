# Customer Feedback Processing Pipeline

Automated customer feedback processing system built with n8n workflow automation, PostgreSQL state management, Ollama AI categorization, and Listmonk email responses.

The system ingests customer feedback from multiple channels (web forms, email, API integrations), categorizes it using local AI models, assigns priority levels based on sentiment analysis, and sends personalized responses through automated email workflows.

## Architecture

```
Feedback Sources ──► n8n Webhook ──► PostgreSQL ──► Ollama Categorization
                                         │                    │
                                         ▼                    ▼
                                   State Tracking ◄── Priority Assignment
                                         │
                                         ▼
                                   Listmonk Email ──► Customer Response
```

### Core Components

- **n8n** — Orchestrates the entire pipeline through three interconnected workflows
- **PostgreSQL** — Stores feedback records with atomic state transitions using advisory locks
- **Ollama (Llama 3)** — Runs locally for feedback categorization, sentiment analysis, and response generation
- **Listmonk** — Handles transactional email delivery with templated responses

## Getting Started

### Prerequisites

- Docker and Docker Compose
- At least 8GB RAM (Ollama model requirements)

### Deployment

```bash
docker compose up -d
```

This starts all services:

| Service    | URL                          | Purpose                    |
|------------|------------------------------|----------------------------|
| n8n        | http://localhost:5678        | Workflow automation UI     |
| PostgreSQL | localhost:5432               | State management           |
| Ollama     | http://localhost:11434       | AI model inference         |
| Listmonk   | http://localhost:9000        | Email campaign management  |

### Configuration

1. **Import n8n workflows** — Upload the three JSON files from `workflows/` through the n8n UI (Settings → Import Workflow)
2. **Configure n8n credentials** — Set up PostgreSQL and HTTP Request credentials in n8n
3. **Pull the Ollama model** — Run `docker compose exec ollama ollama pull llama3` after the stack is running
4. **Set up Listmonk templates** — Import the HTML templates from `listmonk/templates/` into Listmonk's template editor
5. **Configure Listmonk SMTP** — Set your SMTP relay credentials in Listmonk's settings panel

### Sending Feedback

Post feedback to the webhook endpoint:

```bash
curl -X POST http://localhost:5678/webhook/feedback-intake \
  -H "Content-Type: application/json" \
  -d '{
    "source": "web_form",
    "customer_email": "customer1@feedbackdesk.test",
    "customer_name": "Test Customer 1",
    "content": "The checkout process keeps timing out when I try to apply a discount code.",
    "metadata": {
      "page_url": "/checkout",
      "browser": "Chrome 120"
    }
  }'
```

The customer names, email addresses and feedback shown in this README are fictional test data.

## Pipeline Stages

### 1. Feedback Intake (`feedback-intake.json`)

Receives feedback via webhook, validates the payload structure, inserts a new record into PostgreSQL with status `new`, and triggers the categorization workflow.

### 2. AI Categorization (`ai-categorization.json`)

Polls PostgreSQL for feedback with status `new`, acquires an advisory lock on each record to prevent duplicate processing, sends the feedback content to Ollama for categorization and sentiment analysis, then updates the record with:

- **Category** — bug_report, feature_request, complaint, praise, question, other
- **Sentiment** — positive, neutral, negative
- **Priority** — critical, high, medium, low

### 3. Response Automation (`response-automation.json`)

Polls for categorized feedback, generates a personalized response using Ollama, sends the response through Listmonk's transactional email API, and updates the feedback status to `responded`.

## State Management

All status transitions use PostgreSQL advisory locks to guarantee atomic updates, preventing race conditions when multiple workflow executions run concurrently:

```sql
BEGIN;
SELECT pg_advisory_xact_lock(id) FROM feedback WHERE id = $1;
UPDATE feedback SET status = $2, updated_at = NOW() WHERE id = $1 AND status = $3;
COMMIT;
```

The lock is held for the duration of the transaction and released automatically on commit or rollback.

## Project Structure

```
├── docker-compose.yml           # Full stack orchestration
├── db/
│   └── schema.sql               # PostgreSQL schema with state management
├── workflows/
│   ├── feedback-intake.json     # Webhook ingestion workflow
│   ├── ai-categorization.json   # Ollama categorization workflow
│   └── response-automation.json # Email response workflow
├── listmonk/
│   └── templates/
│       ├── acknowledgment.html  # Feedback received confirmation
│       └── resolution.html      # Issue resolution notification
└── docs/
    └── architecture.md          # System architecture details
```

## License

Proprietary, all rights reserved. The repository is public so the code can be read; using, copying or distributing it needs written permission. See [LICENSE](LICENSE).
