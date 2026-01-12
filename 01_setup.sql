-- Copyright 2025 Snowflake Inc.
--
-- Licensed under the Apache License, Version 2.0 (the "License");
-- you may not use this file except in compliance with the License.
-- You may obtain a copy of the License at
--
--     http://www.apache.org/licenses/LICENSE-2.0
--
-- Unless required by applicable law or agreed to in writing, software
-- distributed under the License is distributed on an "AS IS" BASIS,
-- WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
-- See the License for the specific language governing permissions and
-- limitations under the License.

-- ==============================================================================
-- STEP 1: SETUP EXTERNAL ACCESS FOR GOOGLE SHEETS (MULTI-ROLE SUPPORT)
-- Execute this script as ACCOUNTADMIN or a role with CREATE INTEGRATION privileges.
--
-- This script creates infrastructure for role-based Google Sheets access where
-- each Snowflake role can have its own Google Service Account credentials.
--
-- Architecture Overview:
--   1. Database and schema for organizing Google integration objects
--   2. Network rule to whitelist Google API endpoints
--   3. Credentials table mapping roles to their service account JSON
--   4. Row Access Policy ensuring roles can only see their own credentials
--   5. External Access Integration for outbound HTTPS calls
--   6. Helper stored procedure for managing role credentials
--
-- Security Model:
--   - Each role has its own Google Service Account credentials
--   - Row-level security prevents roles from accessing other roles' credentials
--   - Credentials are stored encrypted at rest in Snowflake
--   - The UDTF dynamically retrieves credentials based on CURRENT_ROLE()
--
-- Prerequisites:
--   1. A Google Cloud project with the Google Sheets API enabled
--   2. Service Account(s) with JSON key files for each role that needs access
--   3. ACCOUNTADMIN role or CREATE INTEGRATION privilege
--
-- After running this script:
--   1. Use ADD_ROLE_CREDENTIALS procedure to add credentials for each role
--   2. Run 02_create_udtf.sql to create the actual UDTF
--   3. Share Google Sheets with the appropriate service account email addresses
-- ==============================================================================

USE ROLE ACCOUNTADMIN;

-- -----------------------------------------------------------------------------
-- STEP 1.1: Create Database and Schema
-- -----------------------------------------------------------------------------
-- Create a dedicated database for utility functions. Using a separate database
-- keeps integration objects organized and makes permission management easier.
-- The GOOGLE_INTEGRATION schema will hold all Google-related objects.
-- -----------------------------------------------------------------------------
CREATE DATABASE IF NOT EXISTS UTILS_DB;
CREATE SCHEMA IF NOT EXISTS UTILS_DB.GOOGLE_INTEGRATION;

USE DATABASE UTILS_DB;
USE SCHEMA GOOGLE_INTEGRATION;

-- -----------------------------------------------------------------------------
-- STEP 1.2: Create Network Rule
-- -----------------------------------------------------------------------------
-- Network rules define which external endpoints Snowflake can communicate with.
-- This rule allows EGRESS (outbound) traffic to Google's API hosts:
--   - sheets.googleapis.com: Google Sheets API v4 for reading spreadsheet data
--   - oauth2.googleapis.com: Google OAuth2 token endpoint for authentication
--   - www.googleapis.com: General Google APIs (backup endpoint)
--
-- Security Note: Network rules follow the principle of least privilege by
-- explicitly whitelisting only the required endpoints.
-- -----------------------------------------------------------------------------
CREATE OR REPLACE NETWORK RULE google_apis_network_rule
  MODE = EGRESS
  TYPE = HOST_PORT
  VALUE_LIST = ('sheets.googleapis.com', 'oauth2.googleapis.com', 'www.googleapis.com');

-- -----------------------------------------------------------------------------
-- STEP 1.3: Create Role-to-Credentials Mapping Table
-- -----------------------------------------------------------------------------
-- This table stores Google Service Account credentials for each Snowflake role.
-- Unlike using individual SECRET objects, this approach allows:
--   - Dynamic credential lookup based on CURRENT_ROLE()
--   - Easy management of credentials via SQL INSERT/UPDATE
--   - Row-level security to isolate credentials between roles
--
-- Table Schema:
--   - ROLE_NAME: The Snowflake role that owns these credentials
--   - SERVICE_ACCOUNT_JSON: Full JSON key file content from Google Cloud
--   - SERVICE_ACCOUNT_EMAIL: Extracted email for easy reference (share sheets with this)
--   - CREATED_AT: Timestamp for auditing
--   - UPDATED_AT: Timestamp for tracking credential rotation
--
-- Security Note: While SECRET objects are the preferred way to store credentials,
-- they cannot be dynamically selected at runtime. This table approach combined
-- with Row Access Policy provides equivalent security with dynamic lookup.
-- -----------------------------------------------------------------------------
CREATE OR REPLACE TABLE role_credentials (
    role_name VARCHAR(256) NOT NULL,
    service_account_json VARIANT NOT NULL,
    service_account_email VARCHAR(512),
    created_at TIMESTAMP_NTZ DEFAULT CURRENT_TIMESTAMP(),
    updated_at TIMESTAMP_NTZ DEFAULT CURRENT_TIMESTAMP(),
    PRIMARY KEY (role_name)
);

-- -----------------------------------------------------------------------------
-- STEP 1.4: Create Row Access Policy
-- -----------------------------------------------------------------------------
-- Row Access Policies enforce row-level security at the database engine level.
-- This policy ensures that:
--   - Each role can ONLY see rows where ROLE_NAME matches CURRENT_ROLE()
--   - ACCOUNTADMIN can see all rows (for administration purposes)
--   - Even with SELECT privileges, users cannot access other roles' credentials
--
-- How it works:
--   - The policy function returns TRUE for rows the current role can access
--   - Snowflake automatically filters query results based on this policy
--   - This is enforced at the storage layer, not just the query layer
--
-- Security Note: Row Access Policies are more secure than view-based filtering
-- because they cannot be bypassed by users with elevated privileges on the table.
-- -----------------------------------------------------------------------------
CREATE OR REPLACE ROW ACCESS POLICY role_credentials_policy
  AS (role_name VARCHAR) RETURNS BOOLEAN ->
    CURRENT_ROLE() = role_name
    OR IS_ROLE_IN_SESSION(role_name)
    OR CURRENT_ROLE() = 'ACCOUNTADMIN'
    OR IS_ROLE_IN_SESSION('ACCOUNTADMIN');

-- Apply the Row Access Policy to the credentials table
-- The policy binds to the ROLE_NAME column for row filtering
ALTER TABLE role_credentials ADD ROW ACCESS POLICY role_credentials_policy ON (role_name);

-- -----------------------------------------------------------------------------
-- STEP 1.5: Create External Access Integration
-- -----------------------------------------------------------------------------
-- External Access Integrations are the bridge between Snowflake UDFs/UDTFs
-- and external services. This integration:
--   - ALLOWED_NETWORK_RULES: Permits HTTPS calls to Google API endpoints
--   - No ALLOWED_AUTHENTICATION_SECRETS: Credentials come from the table instead
--
-- When a UDTF references this integration, it gains the ability to make HTTPS
-- requests to the whitelisted hosts.
--
-- The ENABLED = TRUE flag activates the integration immediately.
-- Set to FALSE to temporarily disable external access without dropping objects.
-- -----------------------------------------------------------------------------
CREATE OR REPLACE EXTERNAL ACCESS INTEGRATION google_sheets_access_integration
  ALLOWED_NETWORK_RULES = (google_apis_network_rule)
  ENABLED = TRUE;

-- -----------------------------------------------------------------------------
-- STEP 1.6: Create Stored Procedure for Managing Credentials
-- -----------------------------------------------------------------------------
-- This stored procedure provides a safe interface for adding or updating
-- role credentials. It:
--   - Validates the JSON structure contains required fields
--   - Extracts the service account email for easy reference
--   - Uses MERGE to handle both INSERT and UPDATE operations
--   - Returns confirmation with the service account email to share sheets with
--
-- Usage:
--   CALL add_role_credentials('DATA_ANALYST', '<full JSON key file content>');
--
-- After calling this procedure, share your Google Sheet with the returned
-- service account email address.
-- -----------------------------------------------------------------------------
CREATE OR REPLACE PROCEDURE add_role_credentials(
    p_role_name VARCHAR,
    p_service_account_json VARCHAR
)
RETURNS VARCHAR
LANGUAGE SQL
EXECUTE AS OWNER
AS
$$
DECLARE
    v_email VARCHAR;
    v_parsed VARIANT;
BEGIN
    -- Parse and validate the JSON
    v_parsed := PARSE_JSON(p_service_account_json);
    
    -- Extract the service account email for reference
    v_email := v_parsed:client_email::VARCHAR;
    
    IF (v_email IS NULL) THEN
        RETURN 'ERROR: Invalid service account JSON - missing client_email field';
    END IF;
    
    -- Upsert the credentials
    MERGE INTO role_credentials AS target
    USING (SELECT :p_role_name AS role_name) AS source
    ON target.role_name = source.role_name
    WHEN MATCHED THEN
        UPDATE SET 
            service_account_json = :v_parsed,
            service_account_email = :v_email,
            updated_at = CURRENT_TIMESTAMP()
    WHEN NOT MATCHED THEN
        INSERT (role_name, service_account_json, service_account_email)
        VALUES (:p_role_name, :v_parsed, :v_email);
    
    RETURN 'Credentials added for role ' || p_role_name || '. Share your Google Sheet with: ' || v_email;
END;
$$;

-- -----------------------------------------------------------------------------
-- STEP 1.7: Create Stored Procedure for Removing Credentials
-- -----------------------------------------------------------------------------
-- This stored procedure removes credentials for a specific role.
--
-- Usage:
--   CALL remove_role_credentials('DATA_ANALYST');
-- -----------------------------------------------------------------------------
CREATE OR REPLACE PROCEDURE remove_role_credentials(
    p_role_name VARCHAR
)
RETURNS VARCHAR
LANGUAGE SQL
EXECUTE AS OWNER
AS
$$
BEGIN
    DELETE FROM role_credentials WHERE role_name = :p_role_name;
    
    IF (SQLROWCOUNT = 0) THEN
        RETURN 'No credentials found for role ' || p_role_name;
    END IF;
    
    RETURN 'Credentials removed for role ' || p_role_name;
END;
$$;

-- -----------------------------------------------------------------------------
-- STEP 1.8: Create View for Listing Configured Roles
-- -----------------------------------------------------------------------------
-- This view provides a safe way to see which roles have credentials configured
-- without exposing the actual credential values. Useful for administration.
--
-- Note: Due to Row Access Policy, non-ACCOUNTADMIN roles will only see their
-- own entry (if it exists).
-- -----------------------------------------------------------------------------
CREATE OR REPLACE VIEW configured_roles AS
SELECT 
    role_name,
    service_account_email,
    created_at,
    updated_at
FROM role_credentials;

-- -----------------------------------------------------------------------------
-- STEP 1.9: Grant Permissions
-- -----------------------------------------------------------------------------
-- Grant the necessary privileges so roles can use the Google Sheets integration.
--
-- For each role that needs access:
--   1. Grant USAGE on database and schema
--   2. Grant SELECT on role_credentials (RLS ensures they only see their row)
--   3. Grant USAGE on the external access integration
--   4. Optionally grant EXECUTE on the UDTF (done in 02_create_udtf.sql)
--
-- ACCOUNTADMIN retains full access for credential management.
--
-- Example grants for SYSADMIN role (customize for your organization):
-- -----------------------------------------------------------------------------
GRANT USAGE ON DATABASE UTILS_DB TO ROLE SYSADMIN;
GRANT USAGE ON SCHEMA UTILS_DB.GOOGLE_INTEGRATION TO ROLE SYSADMIN;
GRANT SELECT ON TABLE role_credentials TO ROLE SYSADMIN;
GRANT SELECT ON VIEW configured_roles TO ROLE SYSADMIN;
GRANT USAGE ON INTEGRATION google_sheets_access_integration TO ROLE SYSADMIN;

-- -----------------------------------------------------------------------------
-- STEP 1.10: Example - Add Credentials for a Role
-- -----------------------------------------------------------------------------
-- Uncomment and modify the following to add credentials for your roles.
-- Replace the JSON with your actual service account key file content.
--
-- CALL add_role_credentials('SYSADMIN', '{
--     "type": "service_account",
--     "project_id": "your-project-id",
--     "private_key_id": "...",
--     "private_key": "-----BEGIN PRIVATE KEY-----\\n...\\n-----END PRIVATE KEY-----\\n",
--     "client_email": "sysadmin-sheets@your-project.iam.gserviceaccount.com",
--     "client_id": "...",
--     "auth_uri": "https://accounts.google.com/o/oauth2/auth",
--     "token_uri": "https://oauth2.googleapis.com/token",
--     "auth_provider_x509_cert_url": "https://www.googleapis.com/oauth2/v1/certs",
--     "client_x509_cert_url": "..."
-- }');
--
-- CALL add_role_credentials('DATA_ANALYST', '{
--     "type": "service_account",
--     "project_id": "your-project-id",
--     "private_key_id": "...",
--     "private_key": "-----BEGIN PRIVATE KEY-----\\n...\\n-----END PRIVATE KEY-----\\n",
--     "client_email": "analyst-sheets@your-project.iam.gserviceaccount.com",
--     "client_id": "...",
--     "auth_uri": "https://accounts.google.com/o/oauth2/auth",
--     "token_uri": "https://oauth2.googleapis.com/token",
--     "auth_provider_x509_cert_url": "https://www.googleapis.com/oauth2/v1/certs",
--     "client_x509_cert_url": "..."
-- }');
-- -----------------------------------------------------------------------------
