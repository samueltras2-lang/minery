begin;
alter table minery_business.movements drop constraint if exists movements_kind_check;
alter table minery_business.movements add constraint movements_kind_check check(kind in ('opening','sale','regularization_in','regularization_out','adjustment','void'));
alter table minery_business.sales add column if not exists voided_at timestamptz, add column if not exists voided_reason text, add column if not exists voided_by uuid;
create or replace function public.minery_business_dispatch(p_actor uuid,p_action text,p_payload jsonb default '{}'::jsonb)
returns jsonb language plpgsql security invoker set search_path='' as $$
#variable_conflict use_variable
declare
 shop minery_business.shops; member minery_business.members; product minery_business.products;
 sale minery_business.sales; cmd minery_business.commands; shop_id uuid; key uuid;
 item jsonb; items jsonb:='[]'; line jsonb; updated jsonb; request jsonb; result jsonb;
 amount numeric; quantity integer; unit_price numeric; cost numeric; weight numeric; total numeric:=0;
 product_id uuid; ref text; idx integer; n integer; pending boolean; action_role text;
begin
 if p_actor is null then raise exception 'AUTH_REQUIRED' using errcode='28000'; end if;
 if jsonb_typeof(p_payload) is distinct from 'object' then raise exception 'INVALID_PAYLOAD' using errcode='22023'; end if;
 if p_action='create_shop' then
   if length(btrim(coalesce(p_payload->'profile'->>'name',''))) not between 1 and 150 then raise exception 'SHOP_NAME_REQUIRED' using errcode='22023'; end if;
   insert into minery_business.shops(owner_id,profile) values(p_actor,p_payload->'profile') on conflict(owner_id) do nothing;
   select * into shop from minery_business.shops where owner_id=p_actor;
   insert into minery_business.members(shop_id,user_id,role) values(shop.id,p_actor,'owner') on conflict do nothing;
   return jsonb_build_object('shopId',shop.id);
 end if;
 shop_id:=nullif(p_payload->>'shopId','')::uuid;
 if shop_id is null then select m.shop_id into shop_id from minery_business.members m where m.user_id=p_actor and m.active order by m.shop_id limit 1; end if;
 if shop_id is null and p_action='state' then return jsonb_build_object('onboarding',true); end if;
 select * into member from minery_business.members m where m.shop_id=shop_id and m.user_id=p_actor and m.active;
 if not found then raise exception 'SHOP_FORBIDDEN' using errcode='42501'; end if;
 -- Serialize stock, counters and idempotency for this shop; other shops proceed independently.
 if p_action='state' then
   select * into shop from minery_business.shops s where s.id=shop_id for share;
 else
   select * into shop from minery_business.shops s where s.id=shop_id for update;
 end if;
 if p_action='state' then
   return jsonb_build_object('shopId',shop_id,'role',member.role,'store',shop.profile,
    'products',coalesce((select jsonb_agg(to_jsonb(p)-'shop_id' order by p.created_at) from minery_business.products p where p.shop_id=shop_id),'[]'::jsonb),
    'sales',coalesce((select jsonb_agg(jsonb_build_object('id',s.id,'number','MV-'||lpad(s.number::text,6,'0'),'date',s.created_at,'client',s.client,'phone',s.phone,'payment',s.payment,'items',s.items,'store',s.store,'total',s.total,'voidedAt',s.voided_at,'voidedReason',s.voided_reason) order by s.number) from minery_business.sales s where s.shop_id=shop_id),'[]'::jsonb),
    'movements',coalesce((select jsonb_agg(jsonb_build_object('id',m.id,'ref',p.ref,'qty',m.delta,'cost',m.unit_cost,'date',m.created_at,'provider',m.provider,'document',m.document,'operator',m.created_by,'number','MV-'||lpad(s.number::text,6,'0')) order by m.created_at) from minery_business.movements m join minery_business.products p on p.id=m.product_id left join minery_business.sales s on s.id=m.sale_id where m.shop_id=shop_id and m.kind='regularization_in'),'[]'::jsonb));
 end if;
 if p_action not in ('products','update_product','sale','resolve','settings','void_sale','update_sale') then raise exception 'UNKNOWN_ACTION' using errcode='22023'; end if;
 if member.role='viewer' or (p_action='settings' and member.role<>'owner') or (p_action in ('products','update_product','resolve') and member.role not in ('owner','warehouse')) or (p_action='sale' and member.role not in ('owner','seller')) or (p_action='void_sale' and member.role<>'owner') or (p_action='update_sale' and member.role not in ('owner','seller')) then raise exception 'ROLE_FORBIDDEN' using errcode='42501'; end if;
 key:=(p_payload->>'requestKey')::uuid;
 if key is null then raise exception 'REQUEST_KEY_REQUIRED' using errcode='22023'; end if;
 request:=p_payload-'requestKey';
 select * into cmd from minery_business.commands c where c.shop_id=shop_id and c.request_key=key;
 if found then
   if cmd.action<>p_action or cmd.payload<>request or cmd.actor<>p_actor then raise exception 'IDEMPOTENCY_CONFLICT' using errcode='23505'; end if;
   return cmd.result;
 end if;
 if p_action='settings' then
   if jsonb_typeof(p_payload->'profile') is distinct from 'object' or length(btrim(coalesce(p_payload->'profile'->>'name',''))) not between 1 and 150 then raise exception 'SHOP_NAME_REQUIRED' using errcode='22023'; end if;
   update minery_business.shops s set profile=p_payload->'profile' where s.id=shop_id;
   result:=jsonb_build_object('ok',true);
 elsif p_action='products' then
   if jsonb_typeof(p_payload->'products') is distinct from 'array' or jsonb_array_length(p_payload->'products') not between 1 and 500 then raise exception 'INVALID_PRODUCTS' using errcode='22023'; end if;
   for item in select value from jsonb_array_elements(p_payload->'products') loop
     if item->>'cost' is null then raise exception 'COST_REQUIRED' using errcode='22023'; end if;
     insert into minery_business.products(shop_id,ref,name,material,law,weight,qty,cost,price,location,stones,image)
     values(shop_id,btrim(item->>'ref'),btrim(item->>'name'),item->>'material',item->>'law',(item->>'weight')::numeric,(item->>'qty')::integer,(item->>'cost')::numeric,(item->>'price')::numeric,coalesce(item->>'location',''),coalesce(item->>'stones',''),coalesce(item->>'image','')) returning * into product;
     if product.qty>0 then insert into minery_business.movements(shop_id,product_id,kind,delta,unit_cost,created_by,provider,document) values(shop_id,product.id,'opening',product.qty,product.cost,p_actor,item->>'provider',item->>'document'); end if;
   end loop;
   result:=jsonb_build_object('ok',true);
 elsif p_action='update_product' then
   item:=p_payload->'product';
   if jsonb_typeof(item) is distinct from 'object' then raise exception 'INVALID_PRODUCTS' using errcode='22023'; end if;
   select * into product from minery_business.products p where p.shop_id=shop_id and p.id=(p_payload->>'productId')::uuid for update;
   if not found then raise exception 'INVALID_PRODUCTS' using errcode='22023'; end if;
   quantity:=(item->>'qty')::integer;
   cost:=coalesce((item->>'cost')::numeric,product.cost);
   update minery_business.products p set ref=btrim(item->>'ref'),name=btrim(item->>'name'),material=item->>'material',law=item->>'law',weight=(item->>'weight')::numeric,qty=quantity,cost=cost,price=(item->>'price')::numeric,location=coalesce(item->>'location',''),stones=coalesce(item->>'stones',''),image=coalesce(nullif(item->>'image',''),p.image),updated_at=now() where p.id=product.id;
   if quantity<>product.qty then insert into minery_business.movements(shop_id,product_id,kind,delta,unit_cost,created_by,provider,document) values(shop_id,product.id,'adjustment',quantity-product.qty,cost,p_actor,null,'Ajuste por edición'); end if;
   result:=jsonb_build_object('ok',true);
 elsif p_action='sale' then
   if length(btrim(coalesce(p_payload->>'client',''))) not between 1 and 150 or jsonb_typeof(p_payload->'items') is distinct from 'array' or jsonb_array_length(p_payload->'items') not between 1 and 100 then raise exception 'INVALID_SALE' using errcode='22023'; end if;
   for item in select value from jsonb_array_elements(p_payload->'items') loop
     quantity:=(item->>'qty')::integer; unit_price:=(item->>'price')::numeric;
     if quantity is null or quantity not between 1 and 10000 or unit_price is null or unit_price<=0 or unit_price>10000000000 then raise exception 'INVALID_LINE' using errcode='22023'; end if;
     product_id:=nullif(item->>'productId','')::uuid;
     pending:=false;
     if product_id is not null then
       select * into product from minery_business.products p where p.id=product_id and p.shop_id=shop_id for update;
       if not found then raise exception 'PRODUCT_NOT_FOUND' using errcode='22023'; end if;
       if product.qty<quantity then raise exception 'INSUFFICIENT_STOCK' using errcode='23514'; end if;
       update minery_business.products p set qty=p.qty-quantity,updated_at=now() where p.id=product_id;
     else
       -- A missing product becomes a provisional zero-stock record, owned by this shop.
       pending:=true;
       insert into minery_business.products(shop_id,ref,name,material,law,weight,qty,cost,price,stones,image,location)
       values(shop_id,btrim(item->>'ref'),btrim(item->>'name'),item->>'material',item->>'law',(item->>'weight')::numeric,0,null,unit_price,coalesce(item->>'stones',''),coalesce(item->>'image',''),'Pendiente de ingreso') returning * into product;
       product_id:=product.id;
     end if;
     line:=jsonb_build_object('productId',product_id,'name',product.name,'ref',product.ref,'material',product.material,'law',product.law,'weight',product.weight,'stones',product.stones,'image',product.image,'qty',quantity,'price',round(unit_price,2),'cost',product.cost,'pending',pending);
     items:=items||jsonb_build_array(line);total:=total+quantity*round(unit_price,2);
   end loop;
   insert into minery_business.sales(shop_id,number,request_key,request_body,client,phone,payment,items,total,store,created_by)
    values(shop_id,shop.next_sale,key,request,btrim(p_payload->>'client'),coalesce(p_payload->>'phone',''),p_payload->>'payment',items,total,shop.profile,p_actor) returning * into sale;
   update minery_business.shops s set next_sale=next_sale+1 where s.id=shop_id;
   idx:=0;
   for item in select value from jsonb_array_elements(items) loop
     if not (item->>'pending')::boolean then insert into minery_business.movements(shop_id,product_id,sale_id,line_index,kind,delta,unit_cost,created_by) values(shop_id,(item->>'productId')::uuid,sale.id,idx,'sale',-(item->>'qty')::integer,(item->>'cost')::numeric,p_actor); end if;
     idx:=idx+1;
   end loop;
   result:=jsonb_build_object('saleId',sale.id);
 elsif p_action='resolve' then
   select * into sale from minery_business.sales s where s.shop_id=shop_id and s.id=(p_payload->>'saleId')::uuid for update;
   if not found then raise exception 'SALE_NOT_FOUND' using errcode='22023'; end if;
   idx:=(p_payload->>'index')::integer;
   if idx is null or idx<0 or idx>=jsonb_array_length(sale.items) then raise exception 'LINE_NOT_FOUND' using errcode='22023'; end if;
   item:=sale.items->idx;
   if not (item->>'pending')::boolean then raise exception 'ALREADY_RESOLVED' using errcode='23505'; end if;
   cost:=(p_payload->>'cost')::numeric;
   if cost is null or cost<0 or cost>10000000000 or length(btrim(coalesce(p_payload->>'provider','')))=0 or length(btrim(coalesce(p_payload->>'document','')))=0 then raise exception 'INVALID_ENTRY' using errcode='22023'; end if;
   product_id:=(item->>'productId')::uuid;quantity:=(item->>'qty')::integer;
   update minery_business.products p set cost=round(cost,2),location='Vendido · Regularizado',updated_at=now() where p.id=product_id and p.shop_id=shop_id;
   insert into minery_business.movements(shop_id,product_id,sale_id,line_index,kind,delta,unit_cost,provider,document,created_by)
    values(shop_id,product_id,sale.id,idx,'regularization_in',quantity,cost,p_payload->>'provider',p_payload->>'document',p_actor),
          (shop_id,product_id,sale.id,idx,'regularization_out',-quantity,cost,p_payload->>'provider',p_payload->>'document',p_actor);
   updated:=jsonb_set(sale.items,array[idx::text],item||jsonb_build_object('cost',round(cost,2),'pending',false));
   update minery_business.sales s set items=updated where s.id=sale.id;
   result:=jsonb_build_object('ok',true);
 elsif p_action='void_sale' then
   select * into sale from minery_business.sales s where s.shop_id=shop_id and s.id=(p_payload->>'saleId')::uuid for update;
   if not found then raise exception 'SALE_NOT_FOUND' using errcode='22023'; end if;
   if sale.voided_at is not null then raise exception 'ALREADY_VOIDED' using errcode='23505'; end if;
   if length(btrim(coalesce(p_payload->>'reason','')))<3 or length(p_payload->>'reason')>300 then raise exception 'INVALID_ENTRY' using errcode='22023'; end if;
   for item in select to_jsonb(m) from minery_business.movements m where m.sale_id=sale.id and m.kind='sale' loop
     update minery_business.products p set qty=p.qty-(item->>'delta')::integer,updated_at=now() where p.id=(item->>'product_id')::uuid and p.shop_id=shop_id;
     insert into minery_business.movements(shop_id,product_id,sale_id,line_index,kind,delta,unit_cost,document,created_by)
      values(shop_id,(item->>'product_id')::uuid,sale.id,(item->>'line_index')::integer,'void',-(item->>'delta')::integer,(item->>'unit_cost')::numeric,'Anulación de venta',p_actor);
   end loop;
   update minery_business.sales s set voided_at=now(),voided_reason=btrim(p_payload->>'reason'),voided_by=p_actor where s.id=sale.id;
   result:=jsonb_build_object('ok',true);
 elsif p_action='update_sale' then
   select * into sale from minery_business.sales s where s.shop_id=shop_id and s.id=(p_payload->>'saleId')::uuid for update;
   if not found then raise exception 'SALE_NOT_FOUND' using errcode='22023'; end if;
   if sale.voided_at is not null then raise exception 'ALREADY_VOIDED' using errcode='23505'; end if;
   if length(btrim(coalesce(p_payload->>'client','')))not between 1 and 150 or coalesce(p_payload->>'payment','') not in ('Efectivo','Transferencia','Tarjeta') or length(coalesce(p_payload->>'phone',''))>30 then raise exception 'INVALID_SALE' using errcode='22023'; end if;
   update minery_business.sales s set client=btrim(p_payload->>'client'),phone=btrim(coalesce(p_payload->>'phone','')),payment=p_payload->>'payment' where s.id=sale.id;
   result:=jsonb_build_object('ok',true);
 end if;
 insert into minery_business.commands(shop_id,request_key,action,payload,result,actor) values(shop_id,key,p_action,request,result,p_actor);
 return result;
end $$;
revoke all on function public.minery_business_dispatch(uuid,text,jsonb) from public,anon,authenticated;
grant execute on function public.minery_business_dispatch(uuid,text,jsonb) to service_role;
commit;
