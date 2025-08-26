terraform {
  required_version = ">= 1.9.0"

  required_providers {
    google = "~> 6.43.0"
    random = {
      source  = "hashicorp/random"
      version = ">= 3.1.0"
    }
    archive = {
      source  = "hashicorp/archive"
      version = ">= 2.2.0"
    }
  }
}
provider "google" {
  project = var.gcp_project_id
  region  = var.gcp_region
}

# --- 1. ENABLE NECESSARY APIS ---
resource "google_project_service" "apis" {
  for_each = toset([
    "compute.googleapis.com",
    "sqladmin.googleapis.com",
    "servicenetworking.googleapis.com",
    "secretmanager.googleapis.com",
    "iam.googleapis.com",
    "storage.googleapis.com",
    "bigquery.googleapis.com",
    "cloudfunctions.googleapis.com",
    "cloudbuild.googleapis.com",
    "dataflow.googleapis.com",
    "run.googleapis.com",
    "artifactregistry.googleapis.com",
    "cloudtasks.googleapis.com",
    "vpcaccess.googleapis.com"
  ])
  project            = var.gcp_project_id
  service            = each.key
  disable_on_destroy = false
}

# --- 2. NETWORKING ---
resource "google_compute_network" "vpc_network" {
  project                 = var.gcp_project_id
  name                    = "sandbox-test-vpc"
  auto_create_subnetworks = false
}

resource "google_compute_subnetwork" "subnetwork" {
  project                  = var.gcp_project_id
  name                     = "sandbox-test-subnet"
  ip_cidr_range            = "10.10.0.0/24"
  network                  = google_compute_network.vpc_network.id
  region                   = var.gcp_region
  private_ip_google_access = true
}

# --- 3. PASSWORD & SECRET ---
resource "random_password" "sql_password" {
  length  = 16
  special = true
}

resource "google_secret_manager_secret" "db_password_secret" {
  project   = var.gcp_project_id
  secret_id = "sql-server-password"
  replication {
    auto {}
  }
}

resource "google_secret_manager_secret_version" "db_password_version" {
  secret      = google_secret_manager_secret.db_password_secret.id
  secret_data = random_password.sql_password.result
}

# --- 4. SERVICE ACCOUNT & IAM ---
resource "google_service_account" "pipeline_sa" {
  project      = var.gcp_project_id
  account_id   = "sandbox-pipeline-sa"
  display_name = "Sandbox Pipeline Service Account"
}

resource "google_project_iam_member" "pipeline_sa_roles" {
  for_each = toset([
    "roles/dataflow.worker",
    "roles/dataflow.developer",
    "roles/cloudsql.client",
    "roles/bigquery.dataEditor",
    "roles/storage.objectAdmin",
    "roles/secretmanager.secretAccessor",
    "roles/cloudfunctions.invoker",
    "roles/workflows.invoker",
    "roles/bigquery.jobUser"
  ])
  project = var.gcp_project_id
  role    = each.key
  member  = "serviceAccount:${google_service_account.pipeline_sa.email}"
}

resource "google_service_account_iam_member" "pipeline_sa_act_as_self" {
  service_account_id = google_service_account.pipeline_sa.name
  role               = "roles/iam.serviceAccountUser"
  member             = "serviceAccount:${google_service_account.pipeline_sa.email}"
}


# --- 5. CORE RESOURCES (SQL, GCS, BQ) ---
resource "google_sql_database_instance" "sql_server" {
  name             = "sandbox-sql-server"
  project          = var.gcp_project_id
  database_version = "SQLSERVER_2022_ENTERPRISE"
  region           = var.gcp_region
  root_password    = random_password.sql_password.result

  settings {
    activation_policy            = "NEVER" 
    tier = "db-custom-2-7680"
    ip_configuration {
      ipv4_enabled    = false
      private_network = google_compute_network.vpc_network.id
    }
    disk_size       = 20
    disk_autoresize = true
    database_flags {
      name  = "cloud sql enable bulk insert"
      value = "on"
    }

  }
}

resource "google_sql_database" "database" {
  project  = var.gcp_project_id
  name     = "SandboxDB"
  instance = google_sql_database_instance.sql_server.name
}

resource "google_storage_bucket" "bucket" {
  project       = var.gcp_project_id
  name          = "sandbox-pipeline-bucket-sligro-as1235"
  location      = var.gcp_region
  force_destroy = true
}

resource "google_bigquery_dataset" "dataset" {
  project    = var.gcp_project_id
  dataset_id = "sandbox_dataset"
  location   = var.gcp_region
}

resource "google_compute_global_address" "private_ip_address" {
  project       = var.gcp_project_id
  name          = "private-ip-for-sql"
  purpose       = "VPC_PEERING"
  address_type  = "INTERNAL"
  prefix_length = 16
  network       = google_compute_network.vpc_network.id
}

resource "google_service_networking_connection" "private_vpc_connection" {
  network                 = google_compute_network.vpc_network.id
  service                 = "servicenetworking.googleapis.com"
  reserved_peering_ranges = [google_compute_global_address.private_ip_address.name]
}


# --- 6. WORKFLOW  ---
# resource "google_workflows_workflow" "dataflow_job_orchestrator" {
#   project         = var.gcp_project_id
#   name            = "dwh-replication-workflow"
#   region          = var.gcp_region
#   description     = "Orchestrates the launch of the SQL Server to BigQuery Dataflow job."
#   service_account = google_service_account.pipeline_sa.email

#   source_contents = <<-EOT
#   # This workflow takes no input parameters
#   main:
#     steps:
#       - init:
#           assign:
#             - job_name: ${"dwh-sti-mob-shift-temperature-" + string(sys.now())}
#             - project_id: "${module.project.project_id}"
#             # ... (all other variable assignments remain the same) ...
#             - region: "${var.gcp_region}"
#             - subnetwork: "${google_compute_subnetwork.subnetwork.self_link}"
#             - service_account_email: "${google_service_account.dataflow_pipeline_sa.email}"
#             - temp_gcs_bucket: "${google_storage_bucket.dwh_replication.name}"
#             - sql_instance_ip: "${google_sql_database_instance.mssql_dwh_data.private_ip_address}"
#             - sql_db_name: "PRD_DW2_STI"
#             - sql_password_secret: "projects/${module.project.project_id}/secrets/${google_secret_manager_secret.sql_dwh_initial_root_password.secret_id}/versions/latest"
#             - bq_dataset_id: "${google_bigquery_dataset.prd_staging_in.dataset_id}"
#             - bq_schema_path: "gs://${google_storage_bucket.dwh_replication.name}/schemas/sti_mob_shift_temperature_schema.json"

#       - launch_dataflow_job:
#           call: http.post
#           args:
#             # ... (the entire 'args' block for the API call remains the same) ...
#           result: launch_response

#       - log_launch:
#           call: sys.log
#           args:
#             text: ${"Dataflow job launch response: " + json.encode(launch_response.body)}
#             severity: INFO
#   EOT

# }

# --- 6. CLOUD FUNCTION & DEPLOYMENT ---

resource "google_pubsub_topic" "dataflow_trigger" {
  project = var.gcp_project_id
  name    = "dataflow-trigger"
}

# resource "google_cloud_scheduler_job" "direct_dataflow_trigger" {
#   project     = var.gcp_project_id
#   region      = "europe-west1"
#   name        = "direct-dataflow-sql-to-bq-trigger"
#   description = "Triggers the SQL to BQ Dataflow job directly via HTTP"
#   schedule    = "0 2 * * *" # 2:00 AM daily
#   time_zone   = "UTC"

#   http_target {
#     # The official REST API endpoint for launching a Flex Template
#     uri         = "https://dataflow.googleapis.com/v1b3/projects/${var.gcp_project_id}/locations/${var.gcp_region}/flexTemplates:launch"
#     http_method = "POST"
#     headers = {
#       "Content-Type" = "application/json"
#     }

#     # The service account that will authenticate the API call
#     oidc_token {
#       service_account_email = google_service_account.pipeline_sa.email
#     }

#     # The JSON body of the API request, constructed by Terraform
#     body = base64encode(jsonencode({
#       launchParameter = {
#         jobName = "sandbox-test-salesorders-${formatdate("YYYYMMDD-hhmmss", timestamp())}"

#         containerSpecGcsPath = "gcr.io/dataflow-templates/latest/flex/sqlserver-to-bigquery"

#         parameters = {
#           connectionURL = "jdbc:sqlserver://${google_sql_database_instance.sql_server.private_ip_address}:1433;databaseName=${google_sql_database.database.name};encrypt=false"
#           query         = "SELECT * FROM dbo.SalesOrders"
#           outputTable   = "${var.gcp_project_id}:${google_bigquery_dataset.dataset.dataset_id}.SalesOrders"
#           username      = "sqlserver"
#           password      = "projects/${var.gcp_project_id}/secrets/${google_secret_manager_secret.db_password_secret.secret_id}/versions/latest"
#           isTruncate    = "true"
#         }

#         environment = {
#           serviceAccountEmail = google_service_account.pipeline_sa.email
#           subnetwork          = google_compute_subnetwork.subnetwork.self_link
#           ipConfiguration     = "WORKER_IP_PRIVATE"
#           tempLocation        = "gs://${google_storage_bucket.bucket.name}/temp/"
#           workerRegion        = var.gcp_region
#         }
#       }
#     }))
#   }
# }


# --- 6. DATA PIPELINE FOR SCHEDULING (Replaces Cloud Function) ---

resource "google_data_pipeline_pipeline" "sandbox_test_pipeline" {
  name         = "sandbox-full-refresh-salesorders"
  display_name = "Sandbox Full Refresh - SalesOrders"
  type         = "PIPELINE_TYPE_BATCH"
  state        = "STATE_ACTIVE"
  region       = "europe-west1"
  project      = var.gcp_project_id
  schedule_info {
    schedule  = "0 2 * * *"
    time_zone = "UTC"
  }
  workload {
    dataflow_flex_template_request {
      project_id = var.gcp_project_id
      location   = var.gcp_region # europe-west4

      launch_parameter {
        job_name = "sandbox-test-salesorders"

        parameters = {
          "connectionURL" : "jdbc:sqlserver://${google_sql_database_instance.sql_server.private_ip_address}:1433;databaseName=${google_sql_database.database.name};encrypt=false",
          "query" : "SELECT * FROM dbo.SalesOrders",
          "outputTable" : "${var.gcp_project_id}:${google_bigquery_dataset.dataset.dataset_id}.SalesOrders",
          "bigQueryLoadingTemporaryDirectory" : "gs://${google_storage_bucket.bucket.name}/temp/"
          "username" : "sqlserver",
          "password" : "projects/${var.gcp_project_id}/secrets/${google_secret_manager_secret.db_password_secret.secret_id}/versions/latest",
          "isTruncate" : "true"
        }

        environment {
          subnetwork            = google_compute_subnetwork.subnetwork.self_link
          worker_region         = var.gcp_region # europe-west4
          ip_configuration      = "WORKER_IP_PRIVATE"
          service_account_email = google_service_account.pipeline_sa.email
          temp_location         = "gs://${google_storage_bucket.bucket.name}/temp/"
        }
        container_spec_gcs_path = "gs://dataflow-templates/2025-07-08-00_RC00/flex/SQLServer_to_BigQuery"
      }
    }
  }
}


data "archive_file" "function_zip" {
  type        = "zip"
  source_dir  = "${path.module}/function_source"
  output_path = "${path.module}/function_source.zip"
}

resource "google_storage_bucket_object" "function_upload" {
  name   = "source.zip"
  bucket = google_storage_bucket.bucket.name
  source = data.archive_file.function_zip.output_path
}

resource "google_cloudfunctions2_function" "dataflow_launcher" {
  project    = var.gcp_project_id
  name       = "sandbox-dataflow-launcher"
  location   = var.gcp_region
  depends_on = [google_project_service.apis]

  build_config {
    runtime     = "python311"
    entry_point = "launch_single_table_job"
    source {
      storage_source {
        bucket = google_storage_bucket.bucket.name
        object = google_storage_bucket_object.function_upload.name
      }
    }
  }

  service_config {
    service_account_email = google_service_account.pipeline_sa.email
    ingress_settings      = "ALLOW_INTERNAL_ONLY"
    environment_variables = {
      GCP_PROJECT_ID          = var.gcp_project_id
      GCP_REGION              = var.gcp_region
      SUBNETWORK              = google_compute_subnetwork.subnetwork.self_link
      SERVICE_ACCOUNT_EMAIL   = google_service_account.pipeline_sa.email
      TEMP_GCS_BUCKET         = google_storage_bucket.bucket.name
      SQL_INSTANCE_PRIVATE_IP = google_sql_database_instance.sql_server.private_ip_address
      SQL_DB_NAME             = google_sql_database.database.name
      SQL_PASSWORD_SECRET_ID  = google_secret_manager_secret.db_password_secret.secret_id
      BQ_DATASET_ID           = google_bigquery_dataset.dataset.dataset_id
      BQ_TABLE_ID             = "SalesOrders"
    }
  }

  event_trigger {
    trigger_region = var.gcp_region
    event_type     = "google.cloud.pubsub.topic.v1.messagePublished"
    pubsub_topic   = google_pubsub_topic.dataflow_trigger.id
    retry_policy   = "RETRY_POLICY_RETRY"
  }

}
