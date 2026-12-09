alter table minery_business.products drop constraint if exists products_weight_check;
alter table minery_business.products add constraint products_weight_check check(weight>=0);
