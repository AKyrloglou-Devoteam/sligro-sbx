import functions_framework
import os
from google.cloud import storage, tasks_v2

storage_client = storage.Client()
tasks_client = tasks_v2.CloudTasksClient()

PROJECT_ID = os.environ.get('GCP_PROJECT_ID')
LOCATION = os.environ.get('GCP_REGION')
GCS_BUCKET_NAME = os.environ.get('GCS_BUCKET_NAME')
TASK_QUEUE_ID = os.environ.get('TASK_QUEUE_ID')
TASK_QUEUE_LOCATION = os.environ.get('TASK_QUEUE_LOCATION')
WORKER_URL = os.environ.get('WORKER_URL')
WORKER_SA_EMAIL = os.environ.get('WORKER_SA_EMAIL')

@functions_framework.cloud_event
def dispatch_ingestion_tasks(cloud_event):
    print(f"Dispatcher triggered. Looking for files in gs://{GCS_BUCKET_NAME}/teradata-offload/")
    parent = tasks_client.queue_path(PROJECT_ID, TASK_QUEUE_LOCATION, TASK_QUEUE_ID)
    blobs = storage_client.list_blobs(GCS_BUCKET_NAME, prefix="teradata-offload/")
    
    file_count = 0
    for blob in blobs:
        if blob.name.endswith(".csv"):
            file_path = blob.name
            print(f"Found file: {file_path}. Creating task...")
            
            task = { "http_request": {
                    "http_method": tasks_v2.HttpMethod.POST,
                    "url": WORKER_URL,
                    "headers": {"Content-Type": "application/octet-stream"},
                    "body": file_path.encode(),
                    "oidc_token": { "service_account_email": WORKER_SA_EMAIL },
            } }
            tasks_client.create_task(parent=parent, task=task)
            file_count += 1
            
    print(f"Successfully created {file_count} tasks.")