# **Query Google Sheets Directly in Snowflake**

If you have ever worked in BigQuery, you know the feeling of pure power that comes from the "External Table" feature for Google Sheets. You can write a SQL query that joins a massive 10TB clickstream table against a manually updated Google Sheet maintained by the marketing team, all without moving a single byte of data yourself.

For a long time, Snowflake users have looked at this feature with envy.

Data Analysts live in a world of "official" data and "shadow" data. The official data lives in the warehouse. The shadow data—sales targets, ad-hoc campaign mappings, manual overrides, and event rosters—lives in Google Sheets.

Historically, getting that Sheet data into Snowflake involved one of three painful options:

1. **The "CSV Shuffle":** Download Sheet \-\> Upload to Stage \-\> COPY INTO \-\> Repeat every time the sheet changes.  
2. **The "Ticket Queue":** Ask a Data Engineer to build a Fivetran/Airbyte connector (ETA: 2 weeks).  
3. **The "Python Script":** Run a local pandas script to push data, which breaks when your laptop goes to sleep.

With the release of [**Snowflake External Network Access**](https://docs.snowflake.com/en/developer-guide/external-network-access/external-network-access-overview) and [**Python UDTFs**](https://docs.databricks.com/aws/en/udf/python-udtf) (User Defined Table Functions), the gap can finally be bridged natively.

Here is how you can build a BigQuery-style Google Sheet integration in Snowflake, entirely within SQL.

## **The Architecture: Secure, Direct, and Live**

The process is not simply a file download. A secure tunnel is being built.

![architecture](gsheet_snow_udtf_arch.png)

The solution utilizes modern Snowflake features:

1. **Network Rules**: An allowlist that tells Snowflake, "It is okay to talk to sheets.googleapis.com."  
2. **Role-Based Credentials**: A credentials table with Row Access Policy ensuring each role uses its own Google Service Account.
3. **Row-Level Security**: Snowflake's Row Access Policy ensures roles can only access their own credentials.
4. **Python UDTFs**: A Python function that runs inside Snowflake, handles the OAuth handshake, fetches the data, and pipes it out as rows.

The result? You type this:

```sql
SELECT 
  * 
  FROM 
    TABLE(read_google_sheet(
            '1IWYLRuWf90Qsa0s0wAuddMiFUTm9W6eT5mWa7nbQE',
            'Sheet1!A1:Z'));
```

And you get live data, instantly—using the service account configured for your current role.

## **Multi-Role Security Model**

This solution implements **role-based credential isolation**, allowing different Snowflake roles to access Google Sheets using their own dedicated service accounts.

### Why Role-Based Credentials?

| Benefit | Description |
|---------|-------------|
| **Isolation** | Each team/role has its own Google Service Account with access only to their sheets |
| **Auditability** | Google Cloud logs show which service account accessed which sheet |
| **Least Privilege** | Marketing's service account can't access Finance's sheets, and vice versa |
| **Easy Rotation** | Rotate one role's credentials without affecting others |
| **Self-Service** | Teams can share sheets with their own service account email |

### How It Works

```mermaid
flowchart TB
    subgraph Snowflake
        subgraph Roles["Snowflake Roles"]
            SYSADMIN["SYSADMIN<br/>runs query"]
            DATA_ANALYST["DATA_ANALYST<br/>runs query"]
        end
        
        subgraph CredTable["role_credentials table"]
            direction LR
            Row1["SYSADMIN | {...sysadmin creds}"]
            Row2["DATA_ANALYST | {...analyst creds}"]
            Row3["MARKETING | {...marketing creds}"]
        end
        
        RLS[["🔒 Row Access Policy<br/>filters to CURRENT_ROLE()"]]
        
        subgraph UDTF["read_google_sheet() UDTF"]
            Step1["1. Query credentials for CURRENT_ROLE()"]
            Step2["2. Sign JWT with role's private key"]
            Step3["3. Get OAuth token from Google"]
            Step4["4. Fetch sheet data"]
        end
    end
    
    GoogleAPI[("Google Sheets API<br/>sheets.googleapis.com")]
    
    SYSADMIN --> CredTable
    DATA_ANALYST --> CredTable
    RLS -.-> CredTable
    CredTable --> UDTF
    Step1 --> Step2 --> Step3 --> Step4
    UDTF --> GoogleAPI
```

## **The Use Case: The "Sales Targets" Nightmare**

Let's look at a classic scenario. You are an analyst calculating sales commissions.

* **Fact Table:** SALES\_TRANSACTIONS (Live in Snowflake).  
* **Dimension:** SALES\_REP\_TARGETS (Live in a Google Sheet, edited by the VP of Sales every Monday).

Without this integration, every Monday morning is a fire drill of exporting and importing. With this UDTF, your query looks like this:

```sql
WITH live_targets AS (
    -- Read the live sheet
    SELECT 
        row_data:Rep_ID::STRING as rep_id,
        row_data:Target_Amount::FLOAT as target,
        row_data:Month::STRING as month
    FROM TABLE(read_google_sheet('abc12345...', 'Targets!A:C'))
)
SELECT 
    t.rep_id,
    SUM(s.amount) as actual_sales,
    MAX(t.target) as target_sales,
    (SUM(s.amount) / MAX(t.target)) * 100 as pct_attainment
FROM SALES_TRANSACTIONS s
JOIN live_targets t 
    ON s.rep_id = t.rep_id 
    AND s.month = t.month
GROUP BY 1;
```

When the VP updates the target in the Sheet, you re-run the query. The numbers update. No CSVs. No engineering tickets.

## **How It Works Under the Hood**

The secret sauce is the Python handler. Because Snowflake's environment is secure, installing `google-auth` via `pip` and expecting it to work seamlessly in every environment (especially GovCloud) is not possible.

Instead, a lightweight, robust approach is used, utilizing the standard requests and cryptography libraries to manually sign a JWT (JSON Web Token).

1. **The Lookup**: The Python function queries the `role_credentials` table for the current role's service account JSON (Row Access Policy ensures isolation).
2. **The Sign**: It signs a JWT using the private key from the credentials.
3. **The Exchange**: It sends that JWT to Google's OAuth endpoint to get a temporary Access Token.  
4. **The Fetch**: It calls the Google Sheets API and streams the results back to your SQL query as a variant (JSON) object.

## **Setting It Up**

This solution requires the following roles:

1. **Account Admin**: Sets up the Network Rule, credentials table, Row Access Policy, and External Access Integration (one-time security configuration).  
2. **Account Admin**: Adds credentials for each role using the `add_role_credentials` stored procedure.
3. **DB Admin**: Creates the Python UDTF function.  
4. **Analyst/Engineer**: Queries the data using their role's service account.

### **Step 1: The Google Cloud Side**

1. Create a **Service Account** in GCP for each Snowflake role that needs Google Sheets access. This is a "robot" account to access the Google sheets on your behalf. Follow the guide to [create service accounts](https://docs.cloud.google.com/iam/docs/service-accounts-create).  
2. [Create and download a JSON key](https://docs.cloud.google.com/iam/docs/keys-create-delete#iam-service-account-keys-create-console) for each service account.  
3. Share your Google Sheets with the appropriate service account's email address—just like you would share with a human coworker.

**Best Practice**: Create separate service accounts for different Snowflake roles:
- `sysadmin-sheets@your-project.iam.gserviceaccount.com`
- `data-analyst-sheets@your-project.iam.gserviceaccount.com`
- `marketing-sheets@your-project.iam.gserviceaccount.com`

### **Step 2: The Snowflake Infrastructure**

Run [01\_setup.sql](01_setup.sql) as `ACCOUNTADMIN`. This script creates:

| Object | Purpose |
|--------|---------|
| `UTILS_DB.GOOGLE_INTEGRATION` | Database and schema for all integration objects |
| `google_apis_network_rule` | Network rule allowing egress to Google APIs |
| `role_credentials` | Table mapping roles to their service account JSON |
| `role_credentials_policy` | Row Access Policy for credential isolation |
| `google_sheets_access_integration` | External Access Integration for HTTPS calls |
| `add_role_credentials()` | Stored procedure to add/update role credentials |
| `remove_role_credentials()` | Stored procedure to remove role credentials |
| `configured_roles` | View showing which roles have credentials configured |

```sql
-- Infrastructure setup (run as ACCOUNTADMIN)
USE ROLE ACCOUNTADMIN;

-- Run the setup script
-- This creates network rules, credentials table, row access policy, etc.
@01_setup.sql
```

### **Step 3: Add Credentials for Each Role**

Use the `add_role_credentials` stored procedure to register service account credentials for each role:

```sql
-- Add credentials for SYSADMIN role
CALL add_role_credentials('SYSADMIN', '{
    "type": "service_account",
    "project_id": "your-project-id",
    "private_key_id": "key-id-here",
    "private_key": "-----BEGIN PRIVATE KEY-----\\nMIIEv...\\n-----END PRIVATE KEY-----\\n",
    "client_email": "sysadmin-sheets@your-project.iam.gserviceaccount.com",
    "client_id": "123456789",
    "auth_uri": "https://accounts.google.com/o/oauth2/auth",
    "token_uri": "https://oauth2.googleapis.com/token",
    "auth_provider_x509_cert_url": "https://www.googleapis.com/oauth2/v1/certs",
    "client_x509_cert_url": "https://www.googleapis.com/robot/v1/metadata/x509/..."
}');
-- Returns: Credentials added for role SYSADMIN. Share your Google Sheet with: sysadmin-sheets@your-project.iam.gserviceaccount.com

-- Add credentials for DATA_ANALYST role
CALL add_role_credentials('DATA_ANALYST', '{
    "type": "service_account",
    "project_id": "your-project-id",
    ...
    "client_email": "analyst-sheets@your-project.iam.gserviceaccount.com",
    ...
}');

-- View configured roles (ACCOUNTADMIN sees all, others see only their own)
SELECT * FROM configured_roles;
```

### **Step 4: Create the Function**

Run [02\_create\_udtf.sql](02_create_udtf.sql) to create the Python UDTF:

```sql
USE ROLE ACCOUNTADMIN;
@02_create_udtf.sql

-- Grant execute permission to roles that have credentials configured
GRANT USAGE ON FUNCTION read_google_sheet(STRING, STRING) TO ROLE DATA_ANALYST;
GRANT USAGE ON FUNCTION read_google_sheet(STRING, STRING) TO ROLE MARKETING;
```

### **Step 5: Share Google Sheets**

For each role, share the relevant Google Sheets with that role's service account email:

1. Open the Google Sheet
2. Click "Share"
3. Add the service account email (e.g., `analyst-sheets@your-project.iam.gserviceaccount.com`)
4. Grant "Viewer" access (read-only is sufficient)

## **Usage**

### Basic Query

```sql
SELECT
    *
FROM TABLE(read_google_sheet(
    'your-sheet-id',      -- Google Spreadsheet ID from URL
    'Sheet1!A1:Z'         -- Range in A1 notation
));
```

### Multi-Role Usage

Each role automatically uses its own service account:

```sql
-- As SYSADMIN (uses sysadmin-sheets@... service account)
USE ROLE SYSADMIN;
SELECT * FROM TABLE(read_google_sheet('1ABC123...', 'Sheet1!A:D'));

-- As DATA_ANALYST (uses analyst-sheets@... service account)
USE ROLE DATA_ANALYST;
SELECT * FROM TABLE(read_google_sheet('1XYZ789...', 'Sheet1!A:D'));

-- Each role can only access sheets shared with their service account
```

### Extracting Typed Columns

The `row_data` column is a VARIANT containing JSON. Extract typed columns like this:

```sql
SELECT 
    row_index,
    row_data:Name::STRING as name,
    row_data:Email::STRING as email,
    row_data:Amount::FLOAT as amount,
    row_data:Date::DATE as date
FROM TABLE(read_google_sheet('your-sheet-id', 'Sheet1!A1:D100'));
```

### Joining with Warehouse Data

```sql
WITH sheet_data AS (
    SELECT 
        row_data:customer_id::STRING as customer_id,
        row_data:segment::STRING as segment
    FROM TABLE(read_google_sheet('1ABC...', 'Segments!A:B'))
)
SELECT 
    c.customer_name,
    s.segment,
    SUM(o.amount) as total_orders
FROM customers c
JOIN sheet_data s ON c.id = s.customer_id
JOIN orders o ON c.id = o.customer_id
GROUP BY 1, 2;
```

## **Administration**

### View Configured Roles

```sql
-- As ACCOUNTADMIN, see all configured roles
USE ROLE ACCOUNTADMIN;
SELECT * FROM UTILS_DB.GOOGLE_INTEGRATION.configured_roles;

-- Output:
-- ROLE_NAME     | SERVICE_ACCOUNT_EMAIL                              | CREATED_AT          | UPDATED_AT
-- SYSADMIN      | sysadmin-sheets@your-project.iam.gserviceaccount.com | 2025-01-15 10:00:00 | 2025-01-15 10:00:00
-- DATA_ANALYST  | analyst-sheets@your-project.iam.gserviceaccount.com  | 2025-01-15 10:05:00 | 2025-01-15 10:05:00
```

### Update Credentials

Simply call `add_role_credentials` again—it performs an upsert:

```sql
-- Rotate credentials for a role
CALL add_role_credentials('DATA_ANALYST', '{ ...new JSON key... }');
```

### Remove Credentials

```sql
CALL remove_role_credentials('OLD_ROLE');
```

### Grant Access to New Roles

```sql
-- 1. Add credentials for the new role
CALL add_role_credentials('MARKETING', '{ ...service account JSON... }');

-- 2. Grant necessary permissions
GRANT USAGE ON DATABASE UTILS_DB TO ROLE MARKETING;
GRANT USAGE ON SCHEMA UTILS_DB.GOOGLE_INTEGRATION TO ROLE MARKETING;
GRANT SELECT ON TABLE UTILS_DB.GOOGLE_INTEGRATION.role_credentials TO ROLE MARKETING;
GRANT USAGE ON FUNCTION UTILS_DB.GOOGLE_INTEGRATION.read_google_sheet(STRING, STRING) TO ROLE MARKETING;
```

## **Error Handling**

The UDTF returns errors in the `row_data` column with `row_index = -1`:

| Error | Cause | Solution |
|-------|-------|----------|
| `No Google Sheets credentials configured for role 'X'` | Role has no credentials in the table | Run `add_role_credentials('X', '...')` |
| `API Error 403: The caller does not have permission` | Sheet not shared with service account | Share the sheet with the service account email |
| `API Error 404: Requested entity was not found` | Invalid spreadsheet ID or range | Check the spreadsheet ID and range syntax |
| `Could not decode Service Account JSON` | Malformed JSON in credentials | Re-add credentials with valid JSON |

## **Security Considerations**

1. **Row Access Policy**: The `role_credentials_policy` ensures each role can only read its own credentials row. Even with `SELECT` privileges on the table, roles cannot see other roles' credentials.

2. **Credential Storage**: Credentials are stored in a Snowflake table (encrypted at rest) rather than as SECRET objects. This enables dynamic per-role lookup while maintaining security.

3. **Network Isolation**: The network rule only allows egress to specific Google API endpoints (`sheets.googleapis.com`, `oauth2.googleapis.com`).

4. **Least Privilege**: Each Google Service Account should only have the minimum necessary access to specific sheets.

5. **Audit Trail**: Google Cloud logs all API access by service account, providing full auditability of which role accessed which sheet.

## **Conclusion: Empowering the Analyst**

Data governance is important, but so is agility. By implementing a secure, governed UDTF for Google Sheets with role-based credential isolation, you aren't creating "Shadow IT"—you are bringing the shadows into the light. 

Each team gets their own service account, their own access controls, and their own audit trail. Analysts can join authoritative warehouse data with the messy, human-speed data of the real world, without the friction of ETL pipelines—and without compromising security.

Stop the CSV shuffle. Start querying.

---
# Disclaimer

License: Apache 2.0

This is not an official Snowflake product or feature.
