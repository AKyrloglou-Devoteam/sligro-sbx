resource "google_service_account" "sql_load_sa" {
  project      = var.gcp_project_id
  account_id   = "dwh-sql-load-sa"
  display_name = "DWH SQL Load Pipeline SA"
}

resource "google_project_iam_member" "sql_load_sa_roles" {
  for_each = toset([
    "roles/storage.objectViewer",
    "roles/cloudtasks.enqueuer",
    "roles/run.invoker",
    "roles/cloudsql.client",
    "roles/secretmanager.secretAccessor"
  ])
  project = var.gcp_project_id
  role    = each.key
  member  = "serviceAccount:${google_service_account.sql_load_sa.email}"
}

resource "google_service_account_iam_member" "sql_load_sa_act_as_self" {
  service_account_id = google_service_account.sql_load_sa.name
  role               = "roles/iam.serviceAccountUser"
  member             = "serviceAccount:${google_service_account.sql_load_sa.email}"
}

# --- 3. UPLOAD DUMMY DATA FOR TESTING ---
resource "google_storage_bucket_object" "dummy_data" {
  name   = "teradata-offload/SandboxDB/Products/data.csv"
  bucket = google_storage_bucket.bucket.name
  source = "${path.module}/dummy-data/teradata-offload/SandboxDB/Products/data.csv"
}

# --- 4. ARTIFACT REGISTRY, TASKS QUEUE, WORKER, AND DISPATCHER ---
resource "google_artifact_registry_repository" "worker_repo" {
  project       = var.gcp_project_id
  location      = var.gcp_region
  repository_id = "dwh-replication-workers"
  format        = "DOCKER"
}

resource "google_cloud_tasks_queue" "sql_ingestion_queue" {
  project  = var.gcp_project_id
  name     = "sql-ingestion-queue"
  location = "europe-west1"
  rate_limits {
    max_concurrent_dispatches = 2
  }
  stackdriver_logging_config {
    sampling_ratio = 1
  }
}

resource "null_resource" "worker_docker_build" {
  triggers = {
    source_hash = filesha256("${path.module}/worker/main.py")
  }
  provisioner "local-exec" {
    command = "gcloud builds submit ${path.module}/worker --tag ${google_artifact_registry_repository.worker_repo.location}-docker.pkg.dev/${var.gcp_project_id}/${google_artifact_registry_repository.worker_repo.repository_id}/sql-ingestion-worker:latest --project=${var.gcp_project_id}"
  }
}

resource "google_vpc_access_connector" "sandbox_connector" {
  project       = var.gcp_project_id
  name          = "sandbox-vpc-connector"
  region        = var.gcp_region
  network       = google_compute_network.vpc_network.name
  min_instances = 2
  max_instances = 3


  ip_cidr_range = "10.10.1.0/28"
}

resource "google_compute_firewall" "allow_egress_to_metadata" {
  project   = var.gcp_project_id
  name      = "allow-egress-to-metadata-server"
  network   = google_compute_network.vpc_network.name
  direction = "EGRESS"
  priority  = 1000

  allow {
    protocol = "tcp"
    ports    = ["80"]
  }

  # The fixed IP address for the GCP metadata server
  destination_ranges = ["169.254.169.254/32"]

  # Apply this rule to all resources in your sandbox subnet
  source_ranges = [google_compute_subnetwork.subnetwork.ip_cidr_range]
}

resource "google_cloud_run_v2_service" "worker" {
  project  = var.gcp_project_id
  name     = "sql-ingestion-worker"
  location = var.gcp_region
  ingress  = "INGRESS_TRAFFIC_INTERNAL_ONLY"
  template {
    service_account = google_service_account.sql_load_sa.email
    vpc_access {
      connector = google_vpc_access_connector.sandbox_connector.id
      egress    = "ALL_TRAFFIC"
    }
    containers {
      image = "${google_artifact_registry_repository.worker_repo.location}-docker.pkg.dev/${var.gcp_project_id}/${google_artifact_registry_repository.worker_repo.repository_id}/sql-ingestion-worker:latest"
      env {
        name  = "GCP_PROJECT_ID"
        value = var.gcp_project_id
      }
      env {
        name  = "SQL_HOST"
        value = google_sql_database_instance.sql_server.private_ip_address
      }
      env {
        name  = "SQL_USER"
        value = "sqlserver"
      }
      env {
        name  = "SQL_PASSWORD_SECRET_ID"
        value = google_secret_manager_secret.db_password_secret.secret_id
      }
      env {
        name  = "ERROR_BUCKET_URI"
        value = "s3://storage.googleapis.com/${google_storage_bucket.bucket.name}/gcloudsql_bulk_insert_errors"
      }
      env {
        name  = "GCS_BUCKET_NAME"
        value = google_storage_bucket.bucket.name
      }
    }
  }
}

resource "google_pubsub_topic" "dispatcher_trigger" {
  project = var.gcp_project_id
  name    = "start-sql-ingestion"
}

data "archive_file" "dispatcher_zip" {
  type        = "zip"
  output_path = "${path.module}/dispatcher.zip"
  source_dir  = "${path.module}/dispatcher"
}

resource "google_storage_bucket_object" "dispatcher_source" {
  name   = "source/dispatcher.zip"
  bucket = google_storage_bucket.bucket.name
  source = data.archive_file.dispatcher_zip.output_path
}

resource "google_cloudfunctions2_function" "dispatcher" {
  project  = var.gcp_project_id
  name     = "sql-ingestion-dispatcher"
  location = var.gcp_region
  build_config {
    runtime     = "python311"
    entry_point = "dispatch_ingestion_tasks"
    source {
      storage_source {
        bucket = google_storage_bucket.bucket.name
        object = google_storage_bucket_object.dispatcher_source.name
      }
    }
  }
  service_config {
    service_account_email = google_service_account.sql_load_sa.email
    vpc_connector                 = google_vpc_access_connector.sandbox_connector.id
    vpc_connector_egress_settings = "ALL_TRAFFIC"
    environment_variables = {
      GCP_PROJECT_ID      = var.gcp_project_id
      GCP_REGION          = var.gcp_region
      GCS_BUCKET_NAME     = google_storage_bucket.bucket.name
      TASK_QUEUE_ID       = google_cloud_tasks_queue.sql_ingestion_queue.name
      TASK_QUEUE_LOCATION = "europe-west1"
      WORKER_URL          = google_cloud_run_v2_service.worker.uri
      WORKER_SA_EMAIL     = google_service_account.sql_load_sa.email
    }
  }
  event_trigger {
    trigger_region = var.gcp_region
    event_type     = "google.cloud.pubsub.topic.v1.messagePublished"
    pubsub_topic   = google_pubsub_topic.dispatcher_trigger.id
    retry_policy   = "RETRY_POLICY_RETRY"
  }
}