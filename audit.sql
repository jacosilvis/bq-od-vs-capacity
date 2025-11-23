/*
  BIGQUERY EDITIONS MIGRATION ANALYSIS
  ====================================
  
  Pre-requisites:
  1. Requires 'BigQuery Resource Admin' or 'BigQuery User' permissions.
  2. Must be run in a project with Organization-level visibility if using JOBS_BY_ORGANIZATION 
     (otherwise change to JOBS_BY_PROJECT).

  Variables (Adjust to match your specific rate card):
  - On-Demand: ~$6.88 AUD/TB
  - Capacity (Autoscaling): ~$0.066 AUD/Slot-Hour
  - Logical Storage: ~$0.023 USD/GB
  - Physical Storage: ~$0.052 USD/GB
*/

BEGIN

--------------------------------------------------------------------------------
-- CONFIGURATION VARIABLES
--------------------------------------------------------------------------------
-- Time Windows
DECLARE analysis_days INT64 DEFAULT 120; -- Lookback period for Cost & Sizing analysis
DECLARE volatility_days INT64 DEFAULT 30; -- Lookback period for Peak/Volatility analysis

-- Pricing (AUD/USD mixed based on typical AU billing)
DECLARE cost_per_tb FLOAT64 DEFAULT 6.88; 
DECLARE cost_per_slot_hour FLOAT64 DEFAULT 0.066; 
DECLARE active_logical_price FLOAT64 DEFAULT 0.023; 
DECLARE active_physical_price FLOAT64 DEFAULT 0.052; 

--------------------------------------------------------------------------------
-- STEP 1: COMPUTE INTENSITY AUDIT
-- Goal: Identify projects suitable for Capacity (Compute-Intensive) vs On-Demand (Storage-Intensive).
-- Metric: TB Scanned per Slot Hour
--------------------------------------------------------------------------------
SELECT
  project_id,
  COUNT(*) as job_count,
  
  -- Storage Scanned vs Compute Used
  ROUND(SUM(total_bytes_billed) / POW(1024, 4), 2) AS total_tb_billed,
  ROUND(SUM(total_slot_ms) / (1000*60*60), 2) AS total_slot_hours,
  
  -- TB Scanned per Slot Hour
  ROUND(SAFE_DIVIDE(SUM(total_bytes_billed) / POW(1024, 4), SUM(total_slot_ms) / (1000*60*60)), 2) AS tb_per_slot_hour,

  -- Cost Simulation
  ROUND(SUM(total_bytes_billed) / POW(1024, 4) * cost_per_tb, 0) AS estimated_ondemand_cost,
  ROUND(SUM(total_slot_ms) / (1000*60*60) * cost_per_slot_hour, 0) AS estimated_capacity_cost,
  SAFE_DIVIDE(SUM(total_bytes_billed) / POW(1024, 4), SUM(total_slot_ms) / (1000*60*60))  as scan_process_ratio
FROM
  `region-australia-southeast1`.INFORMATION_SCHEMA.JOBS_BY_ORGANIZATION
WHERE
  creation_time > TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL analysis_days DAY)
  AND job_type = 'QUERY'
GROUP BY
  1
ORDER BY
  estimated_ondemand_cost DESC;

--------------------------------------------------------------------------------
-- STEP 2: VOLATILITY ASSESSMENT
-- Goal: Identify volatile workloads that may exceed autoscaling limits or increase costs.
-- Metric: Volatility Score (Max Slots / Avg Slots)
--------------------------------------------------------------------------------
WITH minute_usage AS (
  SELECT
    project_id,
    TIMESTAMP_TRUNC(creation_time, MINUTE) as usage_minute,
    SUM(total_slot_ms) / (1000 * 60) as avg_slots_in_minute
  FROM
    `region-australia-southeast1`.INFORMATION_SCHEMA.JOBS_BY_ORGANIZATION
  WHERE
    creation_time > TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL volatility_days DAY) 
    AND job_type = 'QUERY'
  GROUP BY 1, 2
)

SELECT
  project_id,
  ROUND(AVG(avg_slots_in_minute), 0) AS average_slot_usage,
  ROUND(MAX(avg_slots_in_minute), 0) AS max_peak_slots,
  
  -- Volatility Score
  -- High score (> 10) indicates high variance between average and peak usage.
  ROUND(MAX(avg_slots_in_minute) / NULLIF(AVG(avg_slots_in_minute), 0), 1) AS volatility_score,

  CASE 
    WHEN MAX(avg_slots_in_minute) > 2000 AND (MAX(avg_slots_in_minute) / NULLIF(AVG(avg_slots_in_minute), 0)) > 10 THEN 'HIGH VOLATILITY: Risk of throttling'
    WHEN MAX(avg_slots_in_minute) < 500 THEN 'LOW VOLATILITY: Suitable for migration'
    ELSE 'REQUIRES TUNING'
  END AS risk_assessment

FROM
  minute_usage
GROUP BY
  project_id
HAVING 
  max_peak_slots > 10 -- Exclude low-volume projects
ORDER BY
  max_peak_slots DESC;

--------------------------------------------------------------------------------
-- STEP 3: STORAGE SAVINGS CALCULATION
-- Goal: Calculate potential savings from switching to Physical (Compressed) Storage billing.
-- Metric: Compression Ratio (> 2.2 indicates Physical billing is likely cheaper)
--------------------------------------------------------------------------------
SELECT
  project_id,
  
  -- Compression Ratio
  ROUND(SAFE_DIVIDE(SUM(active_logical_bytes + long_term_logical_bytes), 
                    SUM(active_physical_bytes + long_term_physical_bytes)), 2) AS compression_ratio,

  -- Current Cost (Logical)
  ROUND((SUM(active_logical_bytes + long_term_logical_bytes) / POW(1024, 3) * active_logical_price), 2) AS current_cost,

  -- Projected Cost (Physical)
  ROUND((SUM(active_physical_bytes + long_term_physical_bytes) / POW(1024, 3) * active_physical_price), 2) AS projected_physical_cost,

  -- Projected Monthly Savings
  ROUND(
    (SUM(active_logical_bytes + long_term_logical_bytes) / POW(1024, 3) * active_logical_price) - 
    (SUM(active_physical_bytes + long_term_physical_bytes) / POW(1024, 3) * active_physical_price)
  , 2) AS potential_monthly_savings

FROM
  `region-australia-southeast1`.INFORMATION_SCHEMA.TABLE_STORAGE_BY_ORGANIZATION
WHERE
  total_logical_bytes > 0
GROUP BY
  1
ORDER BY
  potential_monthly_savings DESC;

--------------------------------------------------------------------------------
-- STEP 4: COMMITMENT SIZING (PER PROJECT)
-- Goal: Estimate baseline slot usage for potential Committed Use Discounts (CUDs).
-- Logic: Uses 20th percentile to identify consistent base load.
--------------------------------------------------------------------------------
WITH hourly_usage AS (
  SELECT
    project_id,
    TIMESTAMP_TRUNC(creation_time, HOUR) as usage_hour,
    SUM(total_slot_ms) / (1000 * 60 * 60) as slot_hours
  FROM
    `region-australia-southeast1`.INFORMATION_SCHEMA.JOBS_BY_ORGANIZATION
  WHERE
    creation_time > TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL analysis_days DAY)
    AND job_type = 'QUERY'
  GROUP BY 1, 2
)

SELECT
  project_id,
  ROUND(MIN(slot_hours), 0) AS min_baseline_slots,
  
  -- Recommended Commitment (20th Percentile)
  -- Represents the slot usage sustained 80% of the time.
  ROUND(APPROX_QUANTILES(slot_hours, 100)[OFFSET(20)], 0) AS recommended_commitment_slots,
  
  ROUND(AVG(slot_hours), 0) AS average_slots,
  ROUND(MAX(slot_hours), 0) AS peak_slots

FROM
  hourly_usage
GROUP BY 
  1
ORDER BY 
  average_slots DESC;

END;
