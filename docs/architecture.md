# System Architecture

## Overview

The Customer Feedback Processing Pipeline is a fully automated system that ingests customer feedback, categorizes it using AI, and sends personalized responses — all without manual intervention for non-critical items.

## Data Flow

```
                    ┌─────────────────────────────────────────┐
                    │            Feedback Sources              │
                    │  (Web Forms, Email, API Integrations)    │
                    └──────────────┬──────────────────────────┘
                                   │
                                   ▼
                    ┌──────────────────────────────┐
                    │  n8n: Feedback Intake         │
                    │  (Webhook + Validation)       │
                    └──────────────┬───────────────┘
                                   │
                                   ▼
┌───────────────────────────────────────────────────────────────┐
│                      PostgreSQL                               │
│                                                               │
│  ┌─────────┐    ┌────────────┐    ┌─────────────┐            │
│  │   new    │───►│ processing │───►│ categorized │            │
│  └─────────┘    └────────────┘    └──────┬──────┘            │
│                                          │                    │
│                                   ┌──────┴──────┐            │
│                                   │  responded  │            │
│                                   └──────┬──────┘            │
│                                          │                    │
│                                   ┌──────┴──────┐            │
│                                   │  resolved   │            │
│                                   └─────────────┘            │
│                                                               │
│  Advisory locks: pg_advisory_xact_lock(feedback_id)          │
│  Skip locked:    FOR UPDATE SKIP LOCKED                      │
└───────────────────────────────────────────────────────────────┘
                    │                         │
                    ▼                         ▼
     ┌──────────────────────┐  ┌──────────────────────────┐
     │  n8n: AI Categorize  │  │  n8n: Response Automation │
     │  (Poll + Process)    │  │  (Poll + Send)            │
     └──────────┬───────────┘  └────────────┬─────────────┘
                │                            │
                ▼                            ▼
     ┌──────────────────┐       ┌────────────────────┐
     │  Ollama (Llama 3) │       │  Ollama (Llama 3)  │
     │  Categorization   │       │  Response Gen       │
     └──────────────────┘       └────────────────────┘
                                             │
                                             ▼
                                 ┌────────────────────┐
                                 │     Listmonk        │
                                 │  (Email Delivery)   │
                                 └────────────────────┘
                                             │
                                             ▼
                                 ┌────────────────────┐
                                 │     Customer        │
                                 │     (Email)         │
                                 └────────────────────┘
```

## Components

### n8n Workflows

Three interconnected workflows handle the pipeline stages:

**Feedback Intake** — Stateless ingestion. Receives webhooks, validates payloads, and writes to PostgreSQL. Triggers the categorization workflow for immediate processing.

**AI Categorization** — Polls every 2 minutes for unprocessed feedback. Uses the `claim_feedback_batch()` function to atomically claim records, preventing duplicate processing across concurrent executions. Calls Ollama for categorization and sentiment analysis.

**Response Automation** — Polls every 5 minutes for categorized feedback. Generates personalized responses through Ollama and delivers them via Listmonk's transactional email API. Critical-priority items are excluded from auto-response and routed to human review.

### PostgreSQL State Management

The database enforces a strict status lifecycle through:

- **Enum types** — Status, sentiment, and priority values are constrained at the database level
- **Advisory locks** — `pg_advisory_xact_lock()` prevents concurrent workflows from processing the same record
- **SKIP LOCKED** — Batch claims use `FOR UPDATE SKIP LOCKED` so parallel workers don't block each other
- **Transition functions** — `transition_feedback_status()` validates the from-status before allowing a transition
- **Audit log** — Every state change is recorded in `feedback_state_log` with timestamp and context

### Ollama

Runs Llama 3 locally for two purposes:

1. **Categorization** — Classifies feedback into categories (bug_report, feature_request, complaint, praise, question, other) and assigns sentiment and priority
2. **Response generation** — Creates personalized, empathetic responses based on the feedback content and categorization

Temperature is set to 0.1 for categorization (deterministic) and 0.7 for response generation (natural-sounding).

### Listmonk

Handles transactional email delivery with two templates:

- **Acknowledgment** — General feedback confirmation (feature requests, praise, questions)
- **Resolution** — Issue-specific response (bug reports, complaints) with a status banner

## Concurrency Model

The system handles concurrent processing safely:

1. Multiple workflow executions can run simultaneously
2. `FOR UPDATE SKIP LOCKED` ensures each record is claimed by exactly one worker
3. Advisory locks prevent TOCTOU races between status check and update
4. The `claim_feedback_batch()` function combines claiming and transitioning in a single transaction
5. Failed transitions (wrong from-status) return false without error, allowing safe retries

## Failure Handling

- Malformed AI responses fall back to default categorization (category: other, sentiment: neutral, priority: medium)
- Critical-priority feedback is excluded from auto-response and requires manual review
- Each workflow stage is idempotent — re-running a poll will only pick up unprocessed records
- Advisory locks are released automatically on transaction rollback
