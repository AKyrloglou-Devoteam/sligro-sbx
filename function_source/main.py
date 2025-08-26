import functions_framework
import os
from googleapiclient.discovery import build
from google.cloud import secretmanager

# Initialize clients outside of the function to reuse them
dataflow = build('dataflow', 'v1b3', cache_discovery=False)
secrets = secretmanager.SecretManagerServiceClient()

# Read configuration from environment variables
PROJECT_ID = os.environ.get('GCP_PROJECT_ID')
LOCATION = os.environ.get('GCP_REGION')
SUBNETWORK = os.environ.get('SUBNETWORK')
SERVICE_ACCOUNT_EMAIL = os.environ.get('SERVICE_ACCOUNT_EMAIL')
TEMP_GCS_BUCKET = os.environ.get('TEMP_GCS_BUCKET')
SQL_INSTANCE_PRIVATE_IP = os.environ.get('SQL_INSTANCE_PRIVATE_IP')
SQL_DB_NAME = os.environ.get('SQL_DB_NAME')
SQL_PASSWORD_SECRET_ID = os.environ.get('SQL_PASSWORD_SECRET_ID')
BQ_DATASET_ID = os.environ.get('BQ_DATASET_ID')
BQ_TABLE_ID = os.environ.get('BQ_TABLE_ID')
TABLE_TO_REFRESH = "SalesOrders"

@functions_framework.cloud_event
def launch_single_table_job(cloud_event):
    """
    HTTP-triggered function to launch a Dataflow job for one table.
    """

    job_name = f"test-refresh-{TABLE_TO_REFRESH.lower()}"
    print(f"Launching Dataflow job '{job_name}' for table '{TABLE_TO_REFRESH}'...")

    parameters = {
        "connectionURL": f"jdbc:sqlserver://{SQL_INSTANCE_PRIVATE_IP}:1433;databaseName={SQL_DB_NAME};encrypt=false",
        "query": f"SELECT * FROM dbo.{TABLE_TO_REFRESH}",
        "outputTable": f"{PROJECT_ID}:{BQ_DATASET_ID}.{BQ_TABLE_ID}",
        "bigQueryLoadingTemporaryDirectory": f"gs://{TEMP_GCS_BUCKET}/temp/",
        "username": "sqlserver",
        "password": f"projects/{PROJECT_ID}/secrets/{SQL_PASSWORD_SECRET_ID}/versions/latest",
        "isTruncate": "true",
        # "createDisposition": "CREATE_IF_NEEDED",
        # "bigQuerySchemaPath": f"gs://{TEMP_GCS_BUCKET}/schema/{BQ_DATASET_ID}_{BQ_TABLE_ID}.json"
    }


    environment = {
        "subnetwork": SUBNETWORK,
        "ipConfiguration": "WORKER_IP_PRIVATE",
        "serviceAccountEmail": SERVICE_ACCOUNT_EMAIL,
        "tempLocation": f"gs://{TEMP_GCS_BUCKET}/temp/"
    }

    body = {
        "launchParameter": {
            "jobName": job_name,
            "containerSpecGcsPath": "gs://dataflow-templates/2025-07-08-00_RC00/flex/SQLServer_to_BigQuery",
            "parameters": parameters,
            "environment": environment
        }
    }

    try:
        req = dataflow.projects().locations().flexTemplates().launch(projectId=PROJECT_ID, location=LOCATION, body=body)
        response = req.execute()
        return f"Successfully started Dataflow job: {response.get('job', {}).get('id')}", 200
    except Exception as e:
        print(f"ERROR launching job: {e}")
        return f"Error launching job: {e}", 500