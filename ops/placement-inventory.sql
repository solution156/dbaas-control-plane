-- psql -XAt -v ON_ERROR_STOP=1 -v cluster_id=...; restricted admin, exactly one cluster.
SELECT coalesce(jsonb_agg(jsonb_build_object('instance',instance_id,'uid',remote_uid,'namespace',namespace,'name',resource_name) ORDER BY instance_id),'[]'::jsonb) FROM dbaas.placements WHERE cluster_id=:'cluster_id'::uuid AND phase<>'retired';
