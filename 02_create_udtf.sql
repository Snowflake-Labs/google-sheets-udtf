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
-- STEP 2: CREATE THE UDTF (MULTI-ROLE SUPPORT)
-- Execute this script as ACCOUNTADMIN (to create the function with table access).
--
-- This UDTF allows querying Google Sheets data directly from Snowflake SQL.
-- It dynamically retrieves credentials based on the caller's CURRENT_ROLE(),
-- enabling multi-tenant access where each role uses its own service account.
--
-- Security Model:
--   - The UDTF queries the role_credentials table to get credentials
--   - Row Access Policy ensures only the current role's credentials are visible
--   - Each role's Google Sheets access is isolated to their service account
--   - Sheets must be shared with the specific service account for each role
--
-- Prerequisites:
--   1. Run 01_setup.sql to create infrastructure and role_credentials table
--   2. Call ADD_ROLE_CREDENTIALS procedure for each role that needs access
--   3. Share Google Sheets with the service account email for each role
--
-- Usage Example:
--   -- As SYSADMIN (using SYSADMIN's service account):
--   USE ROLE SYSADMIN;
--   SELECT * FROM TABLE(read_google_sheet(
--       '1BxiMVs0XRA5nFMdKvBdBZjgmUUqptlbs74OgvE2upms',  -- spreadsheet_id
--       'Sheet1!A1:D10'                                   -- range
--   ));
--
--   -- As DATA_ANALYST (using DATA_ANALYST's service account):
--   USE ROLE DATA_ANALYST;
--   SELECT * FROM TABLE(read_google_sheet(
--       '1BxiMVs0XRA5nFMdKvBdBZjgmUUqptlbs74OgvE2upms',  -- spreadsheet_id
--       'Sheet1!A1:D10'                                   -- range
--   ));
--
-- Output Columns:
--   - ROW_INDEX (INTEGER): 1-based row number (header row excluded), -1 indicates error
--   - ROW_DATA (VARIANT): JSON object mapping column headers to cell values
-- ==============================================================================

USE ROLE ACCOUNTADMIN;
USE DATABASE UTILS_DB;
USE SCHEMA GOOGLE_INTEGRATION;

-- Create the Python UDTF with External Access Integration for Google APIs
CREATE OR REPLACE FUNCTION read_google_sheet(
    spreadsheet_id STRING,
    range_name STRING
)
RETURNS TABLE (
    row_index INTEGER,
    row_data VARIANT
)
LANGUAGE PYTHON
RUNTIME_VERSION = 3.10
HANDLER = 'GoogleSheetHandler'
EXTERNAL_ACCESS_INTEGRATIONS = (google_sheets_access_integration)
PACKAGES = ('requests', 'cryptography', 'snowflake-snowpark-python')
AS $$
"""
Google Sheets UDTF Handler (Multi-Role Support)

This module implements a Snowflake Python UDTF that fetches data from Google Sheets
using the Google Sheets API v4 with Service Account authentication.

Multi-Role Architecture:
    - Credentials are stored in role_credentials table with Row Access Policy
    - The UDTF queries the table using CURRENT_ROLE() to get the right credentials
    - Each role has isolated access using their own Google Service Account
    - Row Access Policy ensures roles cannot see other roles' credentials

Authentication Flow:
    1. Query role_credentials table for current role's service account JSON
    2. Construct a JWT (JSON Web Token) with required claims
    3. Sign the JWT using the service account's private key (RS256)
    4. Exchange the signed JWT for an OAuth2 access token
    5. Use the access token to call the Google Sheets API

The handler caches the access token to avoid re-authentication on every row.
"""

import json
import time
import requests
from cryptography.hazmat.primitives import serialization
from cryptography.hazmat.primitives.asymmetric import padding
from cryptography.hazmat.primitives import hashes
import base64


class GoogleSheetHandler:
    """
    UDTF Handler class for reading Google Sheets data with multi-role support.
    
    Snowflake instantiates this class once per partition. The __init__ method
    is called once, and process() is called for each input row.
    
    Attributes:
        session: Snowpark session for querying the credentials table
        access_token (str): Cached OAuth2 access token for Google APIs
        token_expiry (int): Unix timestamp when the token expires
        current_role (str): Cached role name for credential lookup
    """
    
    def __init__(self):
        """Initialize the handler with empty token cache and Snowpark session."""
        from snowflake.snowpark.context import get_active_session
        self.session = get_active_session()
        self.access_token = None
        self.token_expiry = 0
        self.current_role = None
        self.creds = None

    def get_credentials(self):
        """
        Retrieve service account credentials for the current role.
        
        This method queries the role_credentials table to get the service account
        JSON for the caller's current role. The Row Access Policy on the table
        ensures that only the current role's credentials are visible.
        
        Returns:
            dict: Parsed service account JSON credentials
            
        Raises:
            ValueError: If no credentials are configured for the current role
        """
        if self.creds and self.current_role == self.session.sql("SELECT CURRENT_ROLE()").collect()[0][0]:
            return self.creds
            
        self.current_role = self.session.sql("SELECT CURRENT_ROLE()").collect()[0][0]
        
        result = self.session.sql("""
            SELECT service_account_json 
            FROM UTILS_DB.GOOGLE_INTEGRATION.role_credentials 
            WHERE role_name = CURRENT_ROLE()
        """).collect()
        
        if not result:
            raise ValueError(
                f"No Google Sheets credentials configured for role '{self.current_role}'. "
                f"Ask an administrator to run: CALL add_role_credentials('{self.current_role}', '<service_account_json>');"
            )
        
        creds_json = result[0][0]
        
        if isinstance(creds_json, str):
            self.creds = json.loads(creds_json, strict=False)
        else:
            self.creds = creds_json
            
        return self.creds

    def get_token(self):
        """
        Obtain a valid Google OAuth2 access token using Service Account credentials.
        
        This method implements the Google OAuth2 Service Account flow:
        1. Check if cached token is still valid
        2. If not, retrieve service account credentials from role_credentials table
        3. Create and sign a JWT assertion
        4. Exchange JWT for access token via Google's token endpoint
        
        Returns:
            str: Valid OAuth2 access token for Google Sheets API
            
        Raises:
            ValueError: If credentials cannot be retrieved or parsed
            requests.HTTPError: If token exchange fails
        """
        if self.access_token and time.time() < self.token_expiry:
            return self.access_token

        creds = self.get_credentials()

        now = int(time.time())
        claims = {
            "iss": creds["client_email"],
            "scope": "https://www.googleapis.com/auth/spreadsheets.readonly",
            "aud": "https://oauth2.googleapis.com/token",
            "exp": now + 3600,
            "iat": now
        }

        header = {"alg": "RS256", "typ": "JWT"}
        encoded_header = base64.urlsafe_b64encode(
            json.dumps(header).encode()
        ).decode().rstrip('=')
        encoded_payload = base64.urlsafe_b64encode(
            json.dumps(claims).encode()
        ).decode().rstrip('=')
        to_sign = f"{encoded_header}.{encoded_payload}".encode()

        private_key = serialization.load_pem_private_key(
            creds["private_key"].encode(),
            password=None
        )
        signature = private_key.sign(
            to_sign,
            padding.PKCS1v15(),
            hashes.SHA256()
        )
        encoded_signature = base64.urlsafe_b64encode(signature).decode().rstrip('=')
        jwt_token = f"{encoded_header}.{encoded_payload}.{encoded_signature}"

        response = requests.post(
            "https://oauth2.googleapis.com/token",
            data={
                "grant_type": "urn:ietf:params:oauth:grant-type:jwt-bearer",
                "assertion": jwt_token
            }
        )
        response.raise_for_status()
        data = response.json()

        self.access_token = data["access_token"]
        self.token_expiry = now + data["expires_in"] - 60
        return self.access_token

    def process(self, spreadsheet_id, range_name):
        """
        Process a single input row and yield Google Sheets data.
        
        This is the main UDTF entry point called by Snowflake for each input row.
        It fetches the specified range from the Google Sheet using credentials
        specific to the caller's current role.
        
        Args:
            spreadsheet_id (str): The Google Sheets spreadsheet ID 
                (found in the URL: docs.google.com/spreadsheets/d/{SPREADSHEET_ID}/edit)
            range_name (str): The A1 notation range to fetch 
                (e.g., 'Sheet1!A1:D10' or 'Sheet1' for entire sheet)
        
        Yields:
            tuple: (row_index, row_data) where:
                - row_index (int): 1-based row number, or -1 for errors
                - row_data (dict): Column header -> cell value mapping
        """
        try:
            token = self.get_token()
        except Exception as e:
            yield (-1, {"error": str(e)})
            return

        url = f"https://sheets.googleapis.com/v4/spreadsheets/{spreadsheet_id}/values/{range_name}"
        headers = {"Authorization": f"Bearer {token}"}

        response = requests.get(url, headers=headers)
        if response.status_code != 200:
            yield (-1, {"error": f"API Error {response.status_code}: {response.text}"})
            return

        data = response.json()
        values = data.get('values', [])

        if not values:
            return

        headers = values[0]

        for i, row in enumerate(values[1:]):
            padded_row = row + [None] * (len(headers) - len(row))
            row_dict = dict(zip(headers, padded_row))
            yield (i + 1, row_dict)
$$;

-- -----------------------------------------------------------------------------
-- Grant EXECUTE Permission to Roles
-- -----------------------------------------------------------------------------
-- Grant the ability to call the UDTF to roles that have credentials configured.
-- Each role will automatically use their own service account based on the
-- Row Access Policy on the role_credentials table.
--
-- Add similar grants for any other roles that need access:
-- GRANT USAGE ON FUNCTION read_google_sheet(STRING, STRING) TO ROLE <role_name>;
-- -----------------------------------------------------------------------------
GRANT USAGE ON FUNCTION read_google_sheet(STRING, STRING) TO ROLE SYSADMIN;
