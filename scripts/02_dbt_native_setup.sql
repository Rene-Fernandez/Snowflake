-- =====================================================================
-- 02_dbt_native_setup.sql
-- Run dbt INSIDE Snowflake (dbt Projects on Snowflake) and schedule it
-- with Snowflake Tasks. No external orchestrator or CI is involved.
--
-- Prerequisites (applied by Terraform, see terraform/ops.tf):
--   * Schema FINTECH_PROD.OPS
--   * API integration GITHUB_API_INTEGRATION (USAGE granted to RL_DATA_ENGINEER)
--   * CREATE GIT REPOSITORY / CREATE DBT PROJECT on OPS for RL_DATA_ENGINEER
--   * The dbt project (including dbt_projects_profiles.yml) pushed to `main`
--
-- Run from the repository root as SVC_DBT_EXEC (key-pair auth), e.g.
--       snow sql -c fintech_dbt -f scripts/02_dbt_native_setup.sql
-- =====================================================================

USE ROLE RL_DATA_ENGINEER;
USE WAREHOUSE WH_DBT_M;
USE DATABASE FINTECH_PROD;
USE SCHEMA OPS;

-- ---------------------------------------------------------------------
-- 1. Git repository object (read-only clone of the GitHub repository)
-- ---------------------------------------------------------------------
CREATE GIT REPOSITORY IF NOT EXISTS OPS.FINTECH_REPO
  ORIGIN          = 'https://github.com/Rene-Fernandez/Snowflake'
  API_INTEGRATION = GITHUB_API_INTEGRATION
  COMMENT         = 'Clone of the Fintech demo repository (source of the dbt project).';

-- Pull the latest commits from GitHub. Re-run this before every redeploy.
ALTER GIT REPOSITORY OPS.FINTECH_REPO FETCH;

-- ---------------------------------------------------------------------
-- 2. dbt project object, deployed from the dbt_project/ folder on main
--    The project has no external packages, so no external access
--    integration is needed.
--    DBT_VERSION is pinned to the same minor line as the local dbt (1.10.x).
--    The account default is 1.9.4, which rejects the `arguments:` test
--    syntax used in the schema files. List supported versions with
--    SELECT SYSTEM$SUPPORTED_DBT_VERSIONS();
-- ---------------------------------------------------------------------
CREATE OR REPLACE DBT PROJECT OPS.FINTECH_DBT
  FROM '@FINTECH_PROD.OPS.FINTECH_REPO/branches/main/dbt_project'
  DBT_VERSION    = '1.10.15'
  DEFAULT_TARGET = 'prod'
  COMMENT        = 'Fintech demo dbt project (staging in SILVER, marts in GOLD).';

-- ---------------------------------------------------------------------
-- 3. Task graph: run, then test. Tasks need a user-managed warehouse;
--    serverless tasks cannot execute dbt project objects.
--    Tasks are created SUSPENDED.
-- ---------------------------------------------------------------------
CREATE OR ALTER TASK OPS.TASK_DBT_RUN
  WAREHOUSE = WH_DBT_M
  SCHEDULE  = 'USING CRON 0 6 * * * UTC'
  COMMENT   = 'Daily dbt run (staging + marts) inside Snowflake.'
AS
  EXECUTE DBT PROJECT FINTECH_PROD.OPS.FINTECH_DBT ARGS = 'run --target prod';

CREATE OR ALTER TASK OPS.TASK_DBT_TEST
  WAREHOUSE = WH_DBT_M
  COMMENT   = 'dbt test, chained after the run task.'
  AFTER FINTECH_PROD.OPS.TASK_DBT_RUN
AS
  EXECUTE DBT PROJECT FINTECH_PROD.OPS.FINTECH_DBT ARGS = 'test --target prod';

-- ---------------------------------------------------------------------
-- 4. Verify manually before scheduling anything
-- ---------------------------------------------------------------------
EXECUTE DBT PROJECT FINTECH_PROD.OPS.FINTECH_DBT ARGS = 'run --target prod';
EXECUTE DBT PROJECT FINTECH_PROD.OPS.FINTECH_DBT ARGS = 'test --target prod';

-- ---------------------------------------------------------------------
-- 5. Enable the schedule (children first, then the root). Left commented
--    out on purpose: it makes the graph run daily and consumes credits.
-- ---------------------------------------------------------------------
-- ALTER TASK OPS.TASK_DBT_TEST RESUME;
-- ALTER TASK OPS.TASK_DBT_RUN  RESUME;
--
-- Trigger the graph once on demand:
-- EXECUTE TASK OPS.TASK_DBT_RUN;
--
-- Pause it again:
-- ALTER TASK OPS.TASK_DBT_RUN SUSPEND;
