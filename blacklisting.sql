--------| parameters
/*
 * params.integration -> string
 * params.providers -> array of strings
 * params.months_back -> integer
 */

DECLARE integration STRING DEFAULT 'eu_omio_deutschebahn';
DECLARE providers ARRAY<STRING> DEFAULT ['deutscheBahnPst'];
DECLARE months_back INT64 DEFAULT 60;
DECLARE mode STRING DEFAULT 'train';


---------| all replied schedules + requests |---------------
WITH master_reply AS (

	SELECT  event_uuid,
	        DATE(event_date) AS event_date,
	        departure_date, 
	        departure_pos, -- int
	        arrival_pos,
	        request_id,
	        provider_id,
	        'valid sche' AS sche_type
	        
	FROM `centered-radius-89610`.dwh_raw.b2b_discovery_schedule_reply_v1
	WHERE TRUE
	      AND integration = integration
	      AND partner_id = 'google'
	      AND provider_id IN UNNEST( providers )
	    --   AND is_sold_out = FALSE
	    --   AND availability = 'AVAILABLE'
	      AND departure_pos IS NOT NULL
	      AND arrival_pos IS NOT NULL
	      AND event_date >= TIMESTAMP(DATE_SUB(CURRENT_DATE(), INTERVAL months_back day))

	GROUP BY ALL
	UNION ALL
	SELECT
	        event_uuid,
	        DATE(event_date) AS event_date,
	        departure_date,
	        departure_pos,
	        arrival_pos,
	        request_id,
	        provider_id,
	        CASE WHEN error_type ='SEGMENT_KEY_NOT_FOUND' THEN error_type ELSE 'error' END AS sche_type
	FROM centered-radius-89610.dwh_raw.b2b_discovery_schedule_reply_errors_v1
	WHERE TRUE
	      AND integration = integration
	      AND partner_id = 'google'
	      AND provider_id IN UNNEST(providers)
	      AND departure_pos IS NOT NULL
	      AND arrival_pos IS NOT NULL
	      AND event_date >= TIMESTAMP(DATE_SUB(CURRENT_DATE(), INTERVAL months_back day))

	GROUP BY ALL

)  
-------------------- | booking |---------------------

,enriched_bookings AS (
SELECT 
       booking_uuid,
       departure_place_id, -- int
       arrival_place_id
 FROM `centered-radius-89610.dwh_aggregate.enriched_bookings`,
       UNNEST(service_provider) AS sp
 WHERE TRUE
       AND transaction_ymd >= DATE_SUB(CURRENT_DATE(), INTERVAL months_back day)
       AND sp IN UNNEST(providers)
       AND departure_place_id IS NOT NULL 
       AND arrival_place_id IS NOT NULL
GROUP BY ALL
)
------------------- | clickedout |------------------
,got_clicked AS (
SELECT 
       clickout.search_id,
       searches.search_departure_place_id,---int
       searches.search_arrival_place_id


FROM `centered-radius-89610.dwh_raw.b2b_links_clickouts_v1` AS clickout
LEFT JOIN `centered-radius-89610.dwh_core.searches` AS searches ON clickout.search_id = searches.search_id
WHERE partner_id = 'google'
      AND event_date >= TIMESTAMP(DATE_SUB(CURRENT_DATE(), INTERVAL months_back day))
)
------------------- | searches | -------------------
, search_results AS (

    SELECT 
          departure_pos,
          arrival_pos ,
          CASE WHEN mode = 'train' THEN outbound_results_train
               WHEN mode = 'bus' THEN outbound_results_bus
          END AS mode_result
 
    FROM centered-radius-89610.dwh_raw.b2b_discovery_consumer_searches_v1
    GROUP BY ALL

)
------------------- | priced list|------------------
,cachefiller_routes AS (

	SELECT   
	        CAST(c.from_id AS INT64) AS from_id,
	        CAST(c.to_id AS INT64) AS to_id,
	        provider_id
	         
    FROM centered-radius-89610.b2b_gtw.gtw_cachefiller_routes AS c
    WHERE c.provider_id IN UNNEST(providers)
)
,only_outside_of_cachefiller_routes AS (

     SELECT *
     FROM master_reply AS m
     WHERE NOT EXISTS (
					    SELECT 1
					    FROM cachefiller_routes AS c
					    WHERE c.provider_id = m.provider_id
					      AND c.from_id = m.departure_pos
					      AND c.to_id = m.arrival_pos
					)
)
 -------------------------------------- | aggregation level | ---------------------
,aggregation_level AS (
SELECT 
       f.departure_pos,
       f.arrival_pos,
       COUNT(DISTINCT f.request_id) AS num_of_request_per_road,
       COUNT( DISTINCT f.event_uuid) AS num_of_sche_per_road,
       COUNT( DISTINCT CASE WHEN f.sche_type = 'valid sche' THEN f.event_uuid END) AS num_valid_options,
       COUNT( DISTINCT CASE WHEN f.sche_type = 'SEGMENT_KEY_NOT_FOUND' THEN f.event_uuid END ) AS num_nonFoundError_per_road,
	   COUNT(DISTINCT b.booking_uuid) AS num_of_bookings,
	   COUNT(DISTINCT f.event_date) AS num_of_demand_days,
	   COUNT(DISTINCT clicked.search_id) AS num_of_times_got_clicked,
       SUM(sr.mode_result) AS num_of_founded_results_from_search
     
	 
	   
FROM only_outside_of_cachefiller_routes AS f
LEFT JOIN enriched_bookings AS b ON f.departure_pos = b.departure_place_id AND f.arrival_pos = b.arrival_place_id
LEFT JOIN got_clicked AS clicked ON f.departure_pos = clicked.search_departure_place_id AND f.arrival_pos = clicked.search_arrival_place_id
LEFT JOIN search_results AS sr ON f.departure_pos = sr.departure_pos AND f.arrival_pos = sr.arrival_pos
GROUP BY departure_pos,arrival_pos


) 


--------------------------------| classify black list candidates |--------------------
,quntiles AS (
	
		  SELECT  APPROX_QUANTILES(num_of_request_per_road, 100)[OFFSET(90)] AS q90_requests,
	              APPROX_QUANTILES(num_valid_options, 100)[OFFSET(75)]  AS q75_valid_options
		  FROM aggregation_level
	      WHERE num_of_bookings = 0
	            AND num_of_times_got_clicked = 0
	            AND num_of_sche_per_road != num_nonFoundError_per_road
	            AND num_valid_options != 0
	            AND num_of_demand_days > 7

)
 ,classification AS (
          SELECT  *,
                 
	            CASE WHEN  
                   ---- absolute not existing
		              (num_of_sche_per_road = num_nonFoundError_per_road AND num_of_founded_results_from_search IS NOT NULL AND num_of_founded_results_from_search = 0)
		           OR (num_valid_options = 0  AND num_of_founded_results_from_search IS NOT NULL AND num_of_founded_results_from_search = 0)
                   THEN 'not axisting at all'

                   WHEN
                   --------- google ask for trash
                   (num_of_sche_per_road = num_nonFoundError_per_road AND num_of_founded_results_from_search IS NOT NULL AND num_of_founded_results_from_search != 0)
		           OR (num_valid_options = 0  AND num_of_founded_results_from_search IS NOT NULL AND num_of_founded_results_from_search != 0)
                   THEN 'exist on search but not for google'
                   ----------
                   WHEN 
		             num_of_demand_days <7
		           OR (num_of_demand_days >= 8
		               AND num_of_request_per_road > q.q90_requests
		               AND num_valid_options > q.q75_valid_options
		               ) 
                    THEN 'outside of the treshhold'
		            -- THEN 'candidate for black list'
		            ELSE 'keep'
		        END AS black_list_flag
	       FROM aggregation_level 
	       CROSS JOIN quntiles AS q
           WHERE num_of_bookings = 0 
                  AND num_of_times_got_clicked = 0
  
  )

-- --------------------------------| final result |-------------------------
  
SELECT  data.departure_pos AS from_id,
        places_dep.defaultName AS from_name,
        data.arrival_pos AS to_id,
        places_arr.defaultName AS to_name,
        out.provider_id ,
        data.black_list_flag             
        
FROM classification AS data
LEFT JOIN centered-radius-89610.dwh_raw.torkin_position_v1 AS places_dep ON CAST(places_dep.id AS INT64) = data.departure_pos 
LEFT JOIN centered-radius-89610.dwh_raw.torkin_position_v1 AS places_arr ON CAST(places_arr.id AS INT64) = data.arrival_pos
LEFT JOIN only_outside_of_cachefiller_routes AS out ON out.departure_pos = data.departure_pos AND out.arrival_pos = data.arrival_pos
WHERE black_list_flag != 'keep'
GROUP BY ALL
