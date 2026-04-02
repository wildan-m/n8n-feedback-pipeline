-- Customer Feedback Processing Pipeline
-- PostgreSQL schema with state management and advisory locks

-- Feedback status lifecycle
CREATE TYPE feedback_status AS ENUM (
    'new',
    'processing',
    'categorized',
    'responded',
    'resolved'
);

CREATE TYPE feedback_sentiment AS ENUM (
    'positive',
    'neutral',
    'negative'
);

CREATE TYPE feedback_priority AS ENUM (
    'critical',
    'high',
    'medium',
    'low'
);

-- Core feedback table
CREATE TABLE feedback (
    id              BIGSERIAL PRIMARY KEY,
    source          VARCHAR(50) NOT NULL,
    customer_email  VARCHAR(255),
    customer_name   VARCHAR(255),
    content         TEXT NOT NULL,
    category        VARCHAR(100),
    sentiment       feedback_sentiment,
    priority        feedback_priority,
    status          feedback_status NOT NULL DEFAULT 'new',
    assigned_to     VARCHAR(255),
    ai_response     TEXT,
    metadata        JSONB DEFAULT '{}',
    created_at      TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    updated_at      TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

-- Indexes for status-based polling queries
CREATE INDEX idx_feedback_status ON feedback (status);
CREATE INDEX idx_feedback_status_created ON feedback (status, created_at);
CREATE INDEX idx_feedback_priority ON feedback (priority) WHERE priority IS NOT NULL;
CREATE INDEX idx_feedback_source ON feedback (source);
CREATE INDEX idx_feedback_category ON feedback (category) WHERE category IS NOT NULL;
CREATE INDEX idx_feedback_customer_email ON feedback (customer_email) WHERE customer_email IS NOT NULL;

-- Audit log for state transitions
CREATE TABLE feedback_state_log (
    id              BIGSERIAL PRIMARY KEY,
    feedback_id     BIGINT NOT NULL REFERENCES feedback(id) ON DELETE CASCADE,
    from_status     feedback_status,
    to_status       feedback_status NOT NULL,
    changed_by      VARCHAR(100) NOT NULL DEFAULT 'system',
    context         JSONB DEFAULT '{}',
    created_at      TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX idx_state_log_feedback_id ON feedback_state_log (feedback_id);

-- Atomic status transition function with advisory lock
-- Prevents concurrent workflows from processing the same feedback record
CREATE OR REPLACE FUNCTION transition_feedback_status(
    p_feedback_id   BIGINT,
    p_from_status   feedback_status,
    p_to_status     feedback_status,
    p_changed_by    VARCHAR DEFAULT 'system',
    p_context       JSONB DEFAULT '{}'
) RETURNS BOOLEAN AS $$
DECLARE
    v_updated BOOLEAN;
BEGIN
    -- Acquire transaction-level advisory lock on the feedback record
    -- Lock is automatically released on COMMIT or ROLLBACK
    PERFORM pg_advisory_xact_lock(p_feedback_id);

    -- Attempt the status transition (only succeeds if current status matches)
    UPDATE feedback
    SET status = p_to_status,
        updated_at = NOW()
    WHERE id = p_feedback_id
      AND status = p_from_status;

    v_updated := FOUND;

    -- Log the transition if it succeeded
    IF v_updated THEN
        INSERT INTO feedback_state_log (feedback_id, from_status, to_status, changed_by, context)
        VALUES (p_feedback_id, p_from_status, p_to_status, p_changed_by, p_context);
    END IF;

    RETURN v_updated;
END;
$$ LANGUAGE plpgsql;

-- Claim a batch of feedback records for processing
-- Returns records that were successfully locked and transitioned
CREATE OR REPLACE FUNCTION claim_feedback_batch(
    p_from_status   feedback_status,
    p_to_status     feedback_status,
    p_batch_size    INT DEFAULT 10,
    p_changed_by    VARCHAR DEFAULT 'system'
) RETURNS SETOF feedback AS $$
DECLARE
    v_record feedback;
BEGIN
    FOR v_record IN
        SELECT * FROM feedback
        WHERE status = p_from_status
        ORDER BY created_at ASC
        LIMIT p_batch_size
        FOR UPDATE SKIP LOCKED
    LOOP
        -- Acquire advisory lock and transition
        PERFORM pg_advisory_xact_lock(v_record.id);

        UPDATE feedback
        SET status = p_to_status,
            updated_at = NOW()
        WHERE id = v_record.id
          AND status = p_from_status;

        IF FOUND THEN
            INSERT INTO feedback_state_log (feedback_id, from_status, to_status, changed_by)
            VALUES (v_record.id, p_from_status, p_to_status, p_changed_by);

            v_record.status := p_to_status;
            v_record.updated_at := NOW();
            RETURN NEXT v_record;
        END IF;
    END LOOP;
END;
$$ LANGUAGE plpgsql;

-- Update feedback with AI categorization results
CREATE OR REPLACE FUNCTION update_feedback_categorization(
    p_feedback_id   BIGINT,
    p_category      VARCHAR,
    p_sentiment     feedback_sentiment,
    p_priority      feedback_priority
) RETURNS BOOLEAN AS $$
BEGIN
    PERFORM pg_advisory_xact_lock(p_feedback_id);

    UPDATE feedback
    SET category = p_category,
        sentiment = p_sentiment,
        priority = p_priority,
        status = 'categorized',
        updated_at = NOW()
    WHERE id = p_feedback_id
      AND status = 'processing';

    IF FOUND THEN
        INSERT INTO feedback_state_log (feedback_id, from_status, to_status, changed_by, context)
        VALUES (
            p_feedback_id,
            'processing',
            'categorized',
            'ai_categorization',
            jsonb_build_object('category', p_category, 'sentiment', p_sentiment::text, 'priority', p_priority::text)
        );
        RETURN TRUE;
    END IF;

    RETURN FALSE;
END;
$$ LANGUAGE plpgsql;

-- Dashboard view for monitoring pipeline health
CREATE VIEW feedback_pipeline_stats AS
SELECT
    status,
    COUNT(*) AS count,
    MIN(created_at) AS oldest,
    MAX(created_at) AS newest,
    AVG(EXTRACT(EPOCH FROM (updated_at - created_at)))::INT AS avg_processing_seconds
FROM feedback
GROUP BY status;

-- Category distribution view
CREATE VIEW feedback_category_stats AS
SELECT
    COALESCE(category, 'uncategorized') AS category,
    sentiment,
    priority,
    COUNT(*) AS count
FROM feedback
WHERE status NOT IN ('new', 'processing')
GROUP BY category, sentiment, priority
ORDER BY count DESC;
