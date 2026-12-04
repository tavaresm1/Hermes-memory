-- Schema of the mem0 OSS vector store on tav-memory (Postgres 18 + pgvector 0.8.7)
-- Database: mem0db. Captured from a live instance for documentation purposes.

CREATE EXTENSION IF NOT EXISTS vector;

-- Factual/semantic memories. 768-dim vectors match the nomic-embed-text
-- Ollama embedder (see config/mem0.json.example).
CREATE TABLE mem0 (
    id      uuid PRIMARY KEY,
    vector  vector(768),
    payload jsonb
);

CREATE INDEX mem0_hnsw_idx
    ON mem0 USING hnsw (vector vector_cosine_ops);

-- Full-text fallback / lemmatized search over payload->>'text_lemmatized'
CREATE INDEX mem0_text_lemmatized_idx
    ON mem0 USING gin (to_tsvector('simple'::regconfig, (payload ->> 'text_lemmatized'::text)));

-- Fast filter by user_id/agent_id before the ANN scan
CREATE INDEX mem0_user_agent_idx
    ON mem0 USING btree (((payload ->> 'user_id'::text)), ((payload ->> 'agent_id'::text)));

-- Graph/entity memories (mem0's optional knowledge-graph layer).
-- 1536-dim historically matches an OpenAI-shaped embedder; currently unused
-- in this OSS setup (LLM + embedder are both local Ollama models) but the
-- table exists from mem0's default schema init.
CREATE TABLE mem0_entities (
    id      uuid PRIMARY KEY,
    vector  vector(1536),
    payload jsonb
);

CREATE INDEX mem0_entities_hnsw_idx
    ON mem0_entities USING hnsw (vector vector_cosine_ops);

CREATE INDEX mem0_entities_text_lemmatized_idx
    ON mem0_entities USING gin (to_tsvector('simple'::regconfig, (payload ->> 'text_lemmatized'::text)));
