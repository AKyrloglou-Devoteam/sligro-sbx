import os
import subprocess
from flask import Flask, request
from google.cloud import secretmanager

app = Flask(__name__)

# --- DEBUG: Print when the container instance starts up ---
print("--- CONTAINER INSTANCE INITIALIZING ---")

secrets = secretmanager.SecretManagerServiceClient()

PROJECT_ID = os.environ.get('GCP_PROJECT_ID')
SQL_HOST = os.environ.get('SQL_HOST')
SQL_USER = os.environ.get('SQL_USER')
SQL_PASSWORD_SECRET_ID = os.environ.get('SQL_PASSWORD_SECRET_ID')
ERROR_BUCKET_URI = os.environ.get('ERROR_BUCKET_URI')
GCS_BUCKET_NAME = os.environ.get('GCS_BUCKET_NAME')

db_password = ""
try:
    password_resource_name = f"projects/{PROJECT_ID}/secrets/{SQL_PASSWORD_SECRET_ID}/versions/latest"
    db_password = secrets.access_secret_version(request={"name": password_resource_name}).payload.data.decode("UTF-8")
    print("--- Successfully fetched database password ---")
except Exception as e:
    print(f"--- FATAL ERROR: Could not fetch password: {e} ---")

@app.route("/", methods=["POST"])
def run_task():
    # --- DEBUG: Log the start of a request ---
    print("--- WORKER TASK RECEIVED ---")
    
    file_path = request.data.decode("utf-8")
    if not file_path:
        print("--- ERROR: No file path in request body. Exiting. ---")
        return "ERROR: No file path provided.", 400

    print(f"--- Received file path: {file_path} ---")
    
    parts = file_path.split('/')
    if len(parts) < 4:
        print(f"--- ERROR: Invalid file path format: {file_path}. Exiting. ---")
        return f"ERROR: Invalid file path format: {file_path}", 400

    database_name, table_name, file_name = parts[1], parts[2], parts[3]
    print(f"--- Parsed Info: DB='{database_name}', Table='{table_name}' ---")

    gcs_file_uri = f"s3://storage.googleapis.com/{GCS_BUCKET_NAME}/{file_path}"
    error_file_uri = f"{ERROR_BUCKET_URI}/{database_name}_{table_name}_{file_name}.log"

    # Create a safe version of the command for logging (without password)
    safe_command_str = f"sqlcmd -S {SQL_HOST} -U {SQL_USER} -P *** -N -C -Q 'EXEC msdb.dbo.gcloudsql_bulk_insert...'"
    print(f"--- Preparing to execute command: {safe_command_str} ---")

    command = [
        "sqlcmd", "-S", SQL_HOST, "-U", SQL_USER, "-P", db_password, "-N", "-C",
        "-Q", f"""EXEC msdb.dbo.gcloudsql_bulk_insert 
                  @datasource = 'GCSStorage', @database = '{database_name}', @schema = 'dbo', 
                  @object = '{table_name}', @file = '{gcs_file_uri}', @fieldquote = '\\\"', 
                  @rowterminator = '0x0A', @fieldterminator = ',', 
                  @errorfiledatasource = 'GCSStorageError', @errorfile = '{error_file_uri}';"""
    ]
    
    try:
        result = subprocess.run(command, check=True, text=True, capture_output=True)
        print(f"--- SUCCESS: Subprocess finished. Stdout: {result.stdout} ---")
        return "Task completed successfully.", 200
    except subprocess.CalledProcessError as e:
        print(f"--- FATAL ERROR: Subprocess failed. Stderr: {e.stderr}, Stdout: {e.stdout} ---")
        return f"Task failed: {e.stderr}", 500